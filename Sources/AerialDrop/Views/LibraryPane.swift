import AppKit
import SwiftUI

struct LibraryPane: View {
    static let sortOrderKey = "librarySortOrder"
    let onImport: () -> Void
    let onDropVideo: (URL) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedIDs: Set<String> = []
    @State private var isDayNightExpanded = false
    @State private var selectionAnchorID: String?
    @State private var searchText = ""
    @State private var previewWallpaper: ManagedWallpaper?
    @State private var pendingRemoval: ManagedWallpaper?
    @State private var pendingBulkRemoval: [ManagedWallpaper] = []
    @State private var showingBulkRemoveConfirmation = false
    @State private var showingRemoveConfirmation = false
    @State private var singleRemovalRequiresAcknowledgement = false
    @State private var bulkRemovalRequiresAcknowledgement = false
    @State private var renameTarget: ManagedWallpaper?
    @State private var renameText = ""
    @State private var showingRenameAlert = false
    @State private var highlightTarget: String?
    @State private var dropTargeted = false
    @State private var gridContentWidth: CGFloat = 0
    @State private var keyboardNavScrollTarget: String?
    @FocusState private var focusedCardID: String?
    @AppStorage(LibraryPane.sortOrderKey) private var sortOrder = LibrarySortOrder.title

    static let cardMinimumWidth: CGFloat = 220
    static let cardSpacing: CGFloat = 20

    private let wallpaperColumns = [
        GridItem(.adaptive(minimum: Self.cardMinimumWidth, maximum: 320), spacing: Self.cardSpacing)
    ]

    private var filteredWallpapers: [ManagedWallpaper] {
        let base: [ManagedWallpaper]
        if searchText.isEmpty {
            base = model.wallpapers
        } else {
            base = model.wallpapers.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
        }
        return base.sortedForLibrary(sortOrder)
    }

    private var sortOrderTitle: String {
        switch sortOrder {
        case .title:
            "Title"
        case .recentlyAdded:
            "Recently Added"
        }
    }

    var body: some View {
        libraryState
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .padding(12)
                    .overlay {
                        Label("Drop an MP4 or MOV video", systemImage: "film")
                            .font(.headline)
                            .padding(10)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.catalogueState == .ready, !model.isWorking, let first = urls.first else { return false }
            guard isSupportedImportVideo(first) else {
                dropTargeted = false
                model.activeAlert = AppAlert(
                    title: "Couldn’t Use This File",
                    message: AerialDropError.unsupportedFile.localizedDescription
                )
                return false
            }
            onDropVideo(first)
            return true
        } isTargeted: { targeted in
            guard model.catalogueState == .ready, !model.isWorking else { return }
            dropTargeted = targeted
        }
        .onChange(of: model.operationLabel) { _, label in
            if let label {
                AccessibilityNotification.Announcement(label).post()
            }
        }
        .onAppear {
            applyBulkRecoverySelection()
            applyPendingHighlight()
            normalizeSelection()
        }
        .onChange(of: model.pendingLibraryHighlightID) { _, _ in
            applyPendingHighlight()
        }
        .onChange(of: model.wallpapers) { _, _ in
            normalizeSelection()
        }
        .onChange(of: model.bulkRemovalRecovery) { _, recovery in
            if recovery != nil { applyBulkRecoverySelection() }
        }
        .onChange(of: searchText) { _, _ in
            normalizeSelection()
        }
        .onChange(of: sortOrder) { _, _ in
            normalizeSelection(resetAnchor: true)
        }
        .confirmationDialog(
            removeDialogTitle,
            isPresented: $showingRemoveConfirmation,
            titleVisibility: .visible
        ) {
            if singleRemovalRequiresAcknowledgement {
                Button("Check Again") { retryRemovalPreparation() }
                Button("Open Wallpaper Settings") {
                    cancelRemoval()
                    model.openWallpaperSettings()
                }
                Button("Remove Anyway", role: .destructive) {
                    confirmRemoval(allowingUnverifiedSelection: true)
                }
            } else {
                Button("Remove Wallpaper", role: .destructive) { confirmRemoval() }
            }
            Button("Keep Wallpaper", role: .cancel) { cancelRemoval() }
        } message: {
            Text(removeDialogMessage)
        }
        .confirmationDialog(
            bulkRemoveDialogTitle,
            isPresented: $showingBulkRemoveConfirmation,
            titleVisibility: .visible
        ) {
            if bulkRemovalRequiresAcknowledgement {
                Button("Check Again") { retryBulkRemovalPreparation() }
                Button("Open Wallpaper Settings") {
                    cancelBulkRemoval()
                    model.openWallpaperSettings()
                }
                Button("Remove Anyway", role: .destructive) {
                    confirmBulkRemoval(allowingUnverifiedSelection: true)
                }
            } else {
                Button("Remove \(pendingBulkRemoval.count) Wallpapers", role: .destructive) {
                    confirmBulkRemoval()
                }
            }
            Button("Keep Wallpapers", role: .cancel) { cancelBulkRemoval() }
        } message: {
            Text(bulkRemoveDialogMessage)
        }
        .alert("Rename Wallpaper", isPresented: $showingRenameAlert) {
            TextField("Wallpaper name", text: $renameText)
                .disabled(model.isWorking)
            Button("Rename") { performRename() }
                .keyboardShortcut(.defaultAction)
                .disabled(!canRename)
            Button("Cancel", role: .cancel) { }
        } message: {
            renameMessage
        }
        .sheet(item: $previewWallpaper) { wallpaper in
            WallpaperPreviewView(
                wallpaper: wallpaper,
                isActive: model.activeAerialAssetIDs.containsAerialID(wallpaper.id),
                isAlreadySelected: model.isWallpaperAlreadySelected(wallpaper),
                isSelectionStatusUnknown: model.isSelectionStatusUnknown,
                presentationState: model.wallpaperPresentationState(for: wallpaper),
                isWorking: model.isWorking,
                operationLabel: model.operationLabel,
                onSetWallpaper: { model.setWallpaper(wallpaper) },
                onRename: {
                    previewWallpaper = nil
                    DispatchQueue.main.async { beginRename(wallpaper) }
                },
                onRemove: {
                    previewWallpaper = nil
                    DispatchQueue.main.async { requestRemoval(wallpaper) }
                },
                onReveal: { model.revealInFinder(wallpaper) }
            )
        }
    }

    @ViewBuilder
    private var libraryState: some View {
        switch model.catalogueState {
        case .loading:
            CatalogueAccessView(
                state: model.catalogueState,
                onOpenSettings: model.openWallpaperSettings,
                onCheckAgain: { Task { await model.reload() } }
            )
        case .ready:
            readyLibrary
        case .unavailable:
            CatalogueAccessView(
                state: model.catalogueState,
                onOpenSettings: model.openWallpaperSettings,
                onCheckAgain: { Task { await model.reload() } }
            )
        }
    }

    @ViewBuilder
    private var readyLibrary: some View {
        VStack(spacing: 12) {
            if let label = model.operationLabel {
                operationBanner(label)
            }

            if model.isSelectionStatusUnknown {
                Label(
                    "Couldn’t read the current wallpaper selection — Active status may be out of date.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 24)
                .accessibilityElement(children: .combine)
            }

            if let status = model.catalogueCompatibilityStatus {
                catalogueCompatibilityBanner(status)
            }

            if let recovery = model.bulkRemovalRecovery {
                bulkRecoveryBanner(recovery)
            } else if selectedWallpapers.count > 1 {
                bulkSelectionBanner
            }

            if model.wallpapers.isEmpty {
                scrollableLibrary
            } else {
                scrollableLibrary
                .searchable(text: $searchText, placement: .toolbar, prompt: "Search wallpapers")
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Menu {
                            Picker("Sort by", selection: $sortOrder) {
                                Text("Title").tag(LibrarySortOrder.title)
                                Text("Recently Added").tag(LibrarySortOrder.recentlyAdded)
                            }
                        } label: {
                            Label("Sort: \(sortOrderTitle)", systemImage: "arrow.up.arrow.down")
                        }
                        .disabled(model.wallpapers.count < 2)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func catalogueCompatibilityBanner(_ status: CatalogueCompatibilityStatus) -> some View {
        switch status {
        case .current:
            EmptyView()
        case .repairAvailable:
            compatibilityNotice("The wallpaper catalogue needs an update for this macOS version.") {
                Button("Repair Catalogue") { model.repairCatalogueCompatibility() }
                    .disabled(model.isWorking)
            }
        case .unavailable(let message):
            compatibilityNotice(message) {
                Button("Open Wallpaper Settings") { model.openWallpaperSettings() }
                    .disabled(model.isWorking)
            }
        }
    }

    private func compatibilityNotice<Actions: View>(
        _ message: String, @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                actions()
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
    }

    private var selectedWallpapers: [ManagedWallpaper] {
        model.wallpapers.filter { selectedIDs.contains($0.id) }
    }

    private var bulkSelectionBanner: some View {
        HStack(spacing: 10) {
            Text("\(selectedWallpapers.count) wallpapers selected")
                .font(.callout)
            Spacer()
            Button("Clear Selection") {
                selectedIDs = []
                selectionAnchorID = nil
            }
            .disabled(model.isWorking)
            Button("Remove Selected…", role: .destructive) {
                requestBulkRemoval()
            }
            .disabled(!canBulkRemove)
            .help(bulkRemoveHelp)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
    }

    private func bulkRecoveryBanner(_ recovery: BulkRemovalRecovery) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(recovery.catalogueVerified
                ? "\(recovery.remainingIDs.count) \(recovery.remainingIDs.count == 1 ? "wallpaper still needs" : "wallpapers still need") removal."
                : "Removal status could not be checked. Reload the catalogue before retrying.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Dismiss") { model.dismissBulkRemovalRecovery() }
                    .disabled(model.isWorking)
                if recovery.catalogueVerified {
                    Button("Retry Remaining…", role: .destructive) {
                        prepareBulkRemoval(model.bulkRemovalRetryWallpapers)
                    }
                    .disabled(model.isWorking || model.bulkRemovalRetryWallpapers.isEmpty)
                    .help("Review the remaining wallpapers and check active status again before removal")
                } else {
                    Button("Reload Catalogue", systemImage: "arrow.clockwise") {
                        Task { await model.refreshCataloguePreservingContent() }
                    }
                    .disabled(model.isWorking || model.catalogueRefreshState == .refreshing)
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Removal recovery")
    }

    private func applyBulkRecoverySelection() {
        guard let recovery = model.bulkRemovalRecovery else { return }
        let visibleIDs = filteredWallpapers.map(\.id)
        selectedIDs = recovery.remainingIDs.intersection(Set(visibleIDs))
        selectionAnchorID = visibleIDs.first { selectedIDs.contains($0) }
    }

    private var canBulkRemove: Bool {
        !model.isWorking
            && (
                model.isSelectionStatusUnknown
                    || !selectedWallpapers.contains { model.activeAerialAssetIDs.containsAerialID($0.id) }
            )
    }

    private var bulkRemoveHelp: String {
        if model.isWorking {
            return "Wait for the current operation to finish"
        }
        if model.isSelectionStatusUnknown {
            return "Check the active wallpaper before removing the selected wallpapers"
        }
        if selectedWallpapers.contains(where: { model.activeAerialAssetIDs.containsAerialID($0.id) }) {
            return "One of the selected wallpapers is currently active — choose a different wallpaper first"
        }
        return "Remove the selected wallpapers"
    }

    private func requestBulkRemoval() {
        prepareBulkRemoval(selectedWallpapers)
    }

    private func prepareBulkRemoval(_ wallpapers: [ManagedWallpaper]) {
        guard !wallpapers.isEmpty else { return }
        let ids = Set(wallpapers.map(\.id))
        switch model.removalReadiness(for: ids) {
        case .verifiedInactive:
            pendingBulkRemoval = wallpapers
            bulkRemovalRequiresAcknowledgement = false
            showingBulkRemoveConfirmation = true
        case .verifiedActive:
            cancelBulkRemoval()
            model.reportActiveWallpaperRemovalBlock()
        case .unknown:
            pendingBulkRemoval = wallpapers
            bulkRemovalRequiresAcknowledgement = true
            showingBulkRemoveConfirmation = true
        }
    }

    private func retryBulkRemovalPreparation() {
        let wallpapers = pendingBulkRemoval
        showingBulkRemoveConfirmation = false
        Task {
            await Task.yield()
            prepareBulkRemoval(wallpapers)
        }
    }

    private func cancelBulkRemoval() {
        showingBulkRemoveConfirmation = false
        pendingBulkRemoval = []
        bulkRemovalRequiresAcknowledgement = false
    }

    private func confirmBulkRemoval(allowingUnverifiedSelection: Bool = false) {
        let wallpapers = pendingBulkRemoval
        cancelBulkRemoval()
        guard !wallpapers.isEmpty else { return }
        model.remove(
            wallpapers,
            allowingUnverifiedSelection: allowingUnverifiedSelection
        )
    }

    private func operationBanner(_ label: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(label)
                .font(.callout)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 24)
        .accessibilityElement(children: .combine)
    }

    private var scrollableLibrary: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Keep expandable, wrapping content inside the viewport so it
                // cannot inflate the window's content minimum height.
                VStack(spacing: 12) {
                    DayNightWallpaperSection(isExpanded: $isDayNightExpanded)

                    if model.wallpapers.isEmpty {
                        emptyLibrary
                    } else if filteredWallpapers.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        wallpaperGrid
                    }
                }
            }
            .onChange(of: highlightTarget) { _, target in
                guard let target else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    proxy.scrollTo(target, anchor: .center)
                }
                highlightTarget = nil
            }
            .onChange(of: keyboardNavScrollTarget) { _, target in
                guard let target else { return }
                // LazyVGrid instantiates offscreen cards lazily; scrolling to
                // the destination lets focus actually land (and stay visible).
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    proxy.scrollTo(target, anchor: .center)
                }
                keyboardNavScrollTarget = nil
            }
        }
    }

    private var wallpaperGrid: some View {
        LazyVGrid(columns: wallpaperColumns, spacing: 20) {
            ForEach(filteredWallpapers) { wallpaper in
                WallpaperCard(
                    wallpaper: wallpaper,
                    isSelected: selectedIDs.contains(wallpaper.id),
                    isActive: model.activeAerialAssetIDs.containsAerialID(wallpaper.id),
                    isAlreadySelected: model.isWallpaperAlreadySelected(wallpaper),
                    isSelectionStatusUnknown: model.isSelectionStatusUnknown,
                    presentationState: model.wallpaperPresentationState(for: wallpaper),
                    isWorking: model.isWorking,
                    onSelect: {
                        guard !model.isWorking else { return }
                        select(wallpaper)
                    },
                    onNavigate: handleArrowKeyNavigation,
                    onDoubleClick: { openPreview(wallpaper) },
                    onPreview: { openPreview(wallpaper) },
                    onSetWallpaper: { model.setWallpaper(wallpaper) },
                    onRename: { beginRename(wallpaper) },
                    onReveal: { model.revealInFinder(wallpaper) },
                    onRemove: { requestRemoval(wallpaper) },
                    selectionFocus: $focusedCardID
                )
                .id(wallpaper.id)
            }
        }
        .background(alignment: .leading) {
            // Measures the UNPADDED grid so vertical arrow moves can
            // estimate the adaptive column count exactly.
            GeometryReader { geo in
                Color.clear
                    .onAppear { gridContentWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, width in gridContentWidth = width }
            }
        }
        .padding(24)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.wallpapers)
    }

    /// Selects and scrolls to the wallpaper whose import just completed,
    /// clearing the request so it is applied only once.
    private func applyPendingHighlight() {
        guard let id = model.pendingLibraryHighlightID,
              model.wallpapers.contains(where: { $0.id == id }) else { return }
        if !searchText.isEmpty {
            searchText = ""
        }
        selectedIDs = [id]
        selectionAnchorID = id
        highlightTarget = id
        model.pendingLibraryHighlightID = nil
    }

    /// Applies conventional macOS collection selection semantics in the
    /// current filtered/sorted order.
    private func select(_ wallpaper: ManagedWallpaper) {
        let eventModifiers = NSEvent.modifierFlags
        var modifiers: LibrarySelectionModifiers = []
        if eventModifiers.contains(.command) {
            modifiers.insert(.command)
        }
        if eventModifiers.contains(.shift) {
            modifiers.insert(.shift)
        }
        let result = updatingLibrarySelection(
            LibrarySelectionState(
                selectedIDs: selectedIDs,
                anchorID: selectionAnchorID
            ),
            clickedID: wallpaper.id,
            visibleIDs: filteredWallpapers.map(\.id),
            modifiers: modifiers
        )
        selectedIDs = result.selectedIDs
        selectionAnchorID = result.anchorID
    }

    private func normalizeSelection(resetAnchor: Bool = false) {
        let result = normalizingLibrarySelection(
            LibrarySelectionState(
                selectedIDs: selectedIDs,
                anchorID: selectionAnchorID
            ),
            visibleIDs: filteredWallpapers.map(\.id),
            resetAnchor: resetAnchor
        )
        selectedIDs = result.selectedIDs
        selectionAnchorID = result.anchorID
        if let focused = focusedCardID,
           !filteredWallpapers.contains(where: { $0.id == focused }) {
            focusedCardID = nil
        }
    }

    /// Moves selection and keyboard focus for arrow-key events raised by the
    /// focused card.
    private func handleArrowKeyNavigation(_ direction: LibraryMoveDirection) {
        guard !model.isWorking, !filteredWallpapers.isEmpty else { return }
        let result = movingLibrarySelection(
            LibrarySelectionState(
                selectedIDs: selectedIDs,
                anchorID: selectionAnchorID
            ),
            direction: direction,
            columns: libraryGridColumns(
                availableWidth: gridContentWidth,
                minimumItemWidth: Self.cardMinimumWidth,
                spacing: Self.cardSpacing
            ),
            visibleIDs: filteredWallpapers.map(\.id),
            focusedID: focusedCardID,
            extending: NSEvent.modifierFlags.contains(.shift)
        )
        guard let result else { return }
        selectedIDs = result.state.selectedIDs
        selectionAnchorID = result.state.anchorID
        focusedCardID = result.focusedID
        keyboardNavScrollTarget = result.focusedID
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label("No AerialDrop Wallpapers", systemImage: "rectangle.stack.badge.plus")
        } description: {
            Text("Choose or drop a video to add it to the native Aerial catalogue.")
        } actions: {
            Button("Import Wallpaper", systemImage: "plus", action: onImport)
                .buttonStyle(.borderedProminent)
                .disabled(model.isWorking)
        }
    }

    private var removeDialogTitle: String {
        if singleRemovalRequiresAcknowledgement {
            return "Remove without checking which wallpaper is active?"
        }
        if let name = pendingRemoval?.title {
            return "Remove “\(name)”?"
        }
        return "Remove this wallpaper?"
    }

    private var removeDialogMessage: String {
        if singleRemovalRequiresAcknowledgement {
            return "AerialDrop can’t verify which wallpaper is active. Removing an active wallpaper could leave macOS pointing to missing files. Check again, choose another wallpaper in Wallpaper Settings, or remove anyway."
        }
        return "This removes the wallpaper and its copied video and thumbnail files. Your original source video is untouched — import it again to restore it. A catalogue backup is created first."
    }

    private var bulkRemoveDialogTitle: String {
        bulkRemovalRequiresAcknowledgement
            ? "Remove without checking which wallpaper is active?"
            : "Remove \(pendingBulkRemoval.count) wallpapers?"
    }

    private var bulkRemoveDialogMessage: String {
        if bulkRemovalRequiresAcknowledgement {
            return "AerialDrop can’t verify which wallpaper is active. Removing an active wallpaper could leave macOS pointing to missing files. Check again, choose another wallpaper in Wallpaper Settings, or remove the selected wallpapers anyway."
        }
        return "This removes the selected wallpapers and their copied video and thumbnail files. Your original source videos are untouched — import them again to restore them. A catalogue backup is created first."
    }

    private var canRename: Bool {
        guard let renameTarget, !model.isWorking else { return false }
        let cleanTitle = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !cleanTitle.isEmpty && cleanTitle != renameTarget.title
    }

    /// Mirrors the import pane's duplicate-name warning so both naming paths
    /// share one policy: warn, but permit.
    private var renameDuplicateTitle: String? {
        guard let target = renameTarget else { return nil }
        let clean = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let collides = model.wallpapers.contains {
            $0.id != target.id
                && $0.title.localizedCaseInsensitiveCompare(clean) == .orderedSame
        }
        return collides ? clean : nil
    }

    private var renameMessage: Text {
        var message = "This updates the name shown in System Settings and AerialDrop."
        if let duplicate = renameDuplicateTitle {
            message += "\n\nA wallpaper named “\(duplicate)” already exists."
        }
        return Text(message)
    }

    private func openPreview(_ wallpaper: ManagedWallpaper) {
        selectedIDs = [wallpaper.id]
        selectionAnchorID = wallpaper.id
        previewWallpaper = wallpaper
    }

    private func requestRemoval(_ wallpaper: ManagedWallpaper) {
        // A removal requested for a card inside a multi-selection applies to
        // the whole selection (Delete key, card menu, and preview sheet alike).
        if selectedIDs.count > 1, selectedIDs.contains(wallpaper.id) {
            requestBulkRemoval()
            return
        }
        prepareRemoval(wallpaper)
    }

    private func prepareRemoval(_ wallpaper: ManagedWallpaper) {
        switch model.removalReadiness(for: [wallpaper.id]) {
        case .verifiedInactive:
            pendingRemoval = wallpaper
            singleRemovalRequiresAcknowledgement = false
            showingRemoveConfirmation = true
        case .verifiedActive:
            cancelRemoval()
            model.reportActiveWallpaperRemovalBlock()
        case .unknown:
            pendingRemoval = wallpaper
            singleRemovalRequiresAcknowledgement = true
            showingRemoveConfirmation = true
        }
    }

    private func retryRemovalPreparation() {
        let wallpaper = pendingRemoval
        showingRemoveConfirmation = false
        Task {
            await Task.yield()
            if let wallpaper {
                prepareRemoval(wallpaper)
            }
        }
    }

    private func cancelRemoval() {
        showingRemoveConfirmation = false
        pendingRemoval = nil
        singleRemovalRequiresAcknowledgement = false
    }

    private func confirmRemoval(allowingUnverifiedSelection: Bool = false) {
        let wallpaper = pendingRemoval
        cancelRemoval()
        if let wallpaper {
            model.remove(
                wallpaper,
                allowingUnverifiedSelection: allowingUnverifiedSelection
            )
        }
    }

    private func beginRename(_ wallpaper: ManagedWallpaper) {
        renameTarget = wallpaper
        renameText = wallpaper.title
        showingRenameAlert = true
    }

    private func performRename() {
        if let target = renameTarget {
            model.rename(target, to: renameText)
        }
        renameTarget = nil
    }
}
