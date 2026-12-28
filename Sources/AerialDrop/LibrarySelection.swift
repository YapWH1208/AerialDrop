import CoreGraphics
import Foundation

/// The confirmation and the deletion refer to the same snapshot, even when
/// a retry includes wallpapers outside the current search results.
struct WallpaperRemovalSummary: Equatable {
    let ids: Set<String>
    let hiddenCount: Int
    let all: Bool

    init(_ wallpapers: [ManagedWallpaper], searchText: String, all: Bool = false) {
        ids = Set(wallpapers.map(\.id))
        hiddenCount = wallpapers.count { !$0.matchesSearch(searchText) }
        self.all = all
    }

    static func menuLabel(count: Int) -> String {
        count > 1 ? "Remove \(count) Wallpapers…" : "Remove Wallpaper…"
    }

    func actionTitle(unverified: Bool) -> String {
        let scope = all && ids.count > 1 ? "All " : ""
        let item = ids.count == 1 ? "Wallpaper" : "Wallpapers"
        return "Remove \(scope)\(ids.count) \(item)" + (unverified ? " Anyway" : "")
    }

    func dialogTitle(unverified: Bool) -> String {
        let scope = all && ids.count > 1 ? "all " : ""
        let item = ids.count == 1 ? "wallpaper" : "wallpapers"
        let warning = unverified ? " without checking which wallpaper is active" : ""
        return "Remove \(scope)\(ids.count) \(item)\(warning)?"
    }

    func message(unverified: Bool) -> String {
        var lines: [String] = []
        if hiddenCount > 0 {
            lines.append("Your search hides \(hiddenCount) of the \(ids.count) selected for removal.")
        }
        if unverified {
            lines.append("AerialDrop can’t verify which wallpaper is active. Removing an active wallpaper could leave macOS pointing to missing files.")
        }
        lines.append("This removes the copied videos and thumbnails. Your original videos stay untouched. The catalogue is backed up first.")
        return lines.joined(separator: "\n\n")
    }
}

extension ManagedWallpaper {
    func matchesSearch(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query)
    }
}

struct LibrarySelectionState: Equatable {
    var selectedIDs: Set<String> = []
    var anchorID: String?
}

struct LibrarySelectionModifiers: OptionSet, Sendable {
    let rawValue: Int

    static let command = LibrarySelectionModifiers(rawValue: 1 << 0)
    static let shift = LibrarySelectionModifiers(rawValue: 1 << 1)
}

/// Applies conventional macOS collection selection semantics in the current
/// visible order. Command toggles one item; Shift selects an inclusive range;
/// Command-Shift adds that range to the existing selection.
func updatingLibrarySelection(
    _ state: LibrarySelectionState,
    clickedID: String,
    visibleIDs: [String],
    modifiers: LibrarySelectionModifiers
) -> LibrarySelectionState {
    guard visibleIDs.contains(clickedID) else { return state }

    if modifiers.contains(.shift),
       let anchorID = state.anchorID,
       let anchorIndex = visibleIDs.firstIndex(of: anchorID),
       let clickedIndex = visibleIDs.firstIndex(of: clickedID) {
        let bounds = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
        let rangeIDs = Set(bounds.map { visibleIDs[$0] })
        let selectedIDs = modifiers.contains(.command)
            ? state.selectedIDs.union(rangeIDs)
            : rangeIDs
        return LibrarySelectionState(
            selectedIDs: selectedIDs,
            anchorID: anchorID
        )
    }

    if modifiers.contains(.command) {
        var selectedIDs = state.selectedIDs
        if selectedIDs.contains(clickedID) {
            selectedIDs.remove(clickedID)
        } else {
            selectedIDs.insert(clickedID)
        }
        return LibrarySelectionState(
            selectedIDs: selectedIDs,
            anchorID: clickedID
        )
    }

    return LibrarySelectionState(
        selectedIDs: [clickedID],
        anchorID: clickedID
    )
}

/// Removes selections that are no longer visible and clears an invalid or
/// deliberately reset anchor after filter/order changes.
func normalizingLibrarySelection(
    _ state: LibrarySelectionState,
    visibleIDs: [String],
    resetAnchor: Bool = false
) -> LibrarySelectionState {
    let visibleSet = Set(visibleIDs)
    return LibrarySelectionState(
        selectedIDs: state.selectedIDs.intersection(visibleSet),
        anchorID: resetAnchor || state.anchorID.map(visibleSet.contains) != true
            ? nil
            : state.anchorID
    )
}

enum LibraryMoveDirection: Sendable {
    case left
    case right
    case up
    case down
}

struct LibraryMoveResult: Equatable {
    let state: LibrarySelectionState
    /// The item that should receive keyboard focus after the move.
    let focusedID: String?
}

/// Moves keyboard selection one card in the requested direction within the
/// current visible order. Left/right always step ±1; up/down step ±`columns`
/// (the caller estimates the adaptive grid's column count). A move that would
/// leave the collection does nothing (no wrap-around), mirroring macOS
/// collection views. With `extending`, the selection becomes the range from
/// the unchanged anchor to the destination, mirroring shift-click, so
/// shift-arrows can contract as well as extend.
func movingLibrarySelection(
    _ state: LibrarySelectionState,
    direction: LibraryMoveDirection,
    columns: Int,
    visibleIDs: [String],
    focusedID: String? = nil,
    extending: Bool
) -> LibraryMoveResult? {
    guard !visibleIDs.isEmpty else { return nil }
    let columnStep = max(1, columns)
    let offset: Int
    switch direction {
    case .left: offset = -1
    case .right: offset = 1
    case .up: offset = -columnStep
    case .down: offset = columnStep
    }

    // The anchor defines a Shift range, but the next arrow starts at keyboard
    // focus so repeated arrows can extend and then contract that range.
    let baseIndex: Int?
    if let focusedID, let index = visibleIDs.firstIndex(of: focusedID) {
        baseIndex = index
    } else if let anchor = state.anchorID, let index = visibleIDs.firstIndex(of: anchor) {
        baseIndex = index
    } else if state.selectedIDs.count == 1,
              let only = state.selectedIDs.first,
              let index = visibleIDs.firstIndex(of: only) {
        baseIndex = index
    } else {
        baseIndex = nil
    }

    guard let base = baseIndex else {
        let targetIndex = offset > 0 ? 0 : visibleIDs.count - 1
        let target = visibleIDs[targetIndex]
        return LibraryMoveResult(
            state: LibrarySelectionState(selectedIDs: [target], anchorID: target),
            focusedID: target
        )
    }

    let newIndex = base + offset
    guard visibleIDs.indices.contains(newIndex) else { return nil }
    let destination = visibleIDs[newIndex]

    let newState: LibrarySelectionState
    if extending,
       let anchor = state.anchorID,
       let anchorIndex = visibleIDs.firstIndex(of: anchor) {
        // Replace with the anchor..destination range so shift-arrows can both
        // extend and contract, exactly like shift-click.
        let bounds = min(anchorIndex, newIndex)...max(anchorIndex, newIndex)
        newState = LibrarySelectionState(
            selectedIDs: Set(bounds.map { visibleIDs[$0] }),
            anchorID: anchor
        )
    } else {
        newState = LibrarySelectionState(selectedIDs: [destination], anchorID: destination)
    }
    return LibraryMoveResult(state: newState, focusedID: destination)
}

/// Estimates the adaptive grid's column count for arrow-key vertical moves by
/// mirroring how an adaptive item list fits `minimumItemWidth`-wide cards with
/// `spacing` gaps inside `availableWidth`. An approximation is acceptable:
/// horizontal moves are exact single steps regardless of the estimate.
func libraryGridColumns(
    availableWidth: CGFloat,
    minimumItemWidth: CGFloat,
    spacing: CGFloat
) -> Int {
    guard availableWidth.isFinite, availableWidth > 0, minimumItemWidth > 0 else { return 1 }
    return max(1, Int((availableWidth + spacing) / (minimumItemWidth + spacing)))
}
