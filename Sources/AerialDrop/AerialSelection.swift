import Foundation

// Use this key only for comparisons. Filenames, snapshots and native payloads
// must keep the original spelling, including case-sensitive legacy identifiers.
extension String {
    var aerialIdentity: String { UUID(uuidString: self)?.uuidString ?? self }
}

extension Set where Element == String {
    var aerialIdentities: Set<String> { Set(map(\.aerialIdentity)) }

    func containsAerialID(_ id: String) -> Bool {
        if contains(id) { return true }
        guard let uuid = UUID(uuidString: id) else { return false }
        return contains { UUID(uuidString: $0) == uuid }
    }

    func isDisjointFromAerialIDs(_ other: Set<String>) -> Bool {
        aerialIdentities.isDisjoint(with: other.aerialIdentities)
    }
}

/// The observed native selection forms. Group membership belongs to the
/// manifest; this request describes only the selection plist identity/options.
enum AerialSelectionRequest: Equatable, Sendable {
    case single(assetID: String)
    case fixedVariant(assetID: String)
    case automatic(groupID: String)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.single, .single), (.fixedVariant, .fixedVariant), (.automatic, .automatic):
            lhs.assetID.aerialIdentity == rhs.assetID.aerialIdentity
        default:
            false
        }
    }

    var assetID: String {
        switch self {
        case .single(let id), .fixedVariant(let id), .automatic(let id): id
        }
    }
}

enum AerialSelectionTarget: Equatable, Hashable, Sendable {
    case allSpacesAndDisplays
    case systemDefault
    case space(String)
}

struct AerialTargetSelection: Equatable, Sendable {
    let target: AerialSelectionTarget
    /// Every native Aerial configuration reference, even with unfamiliar options.
    let rawAssetIDs: Set<String>
    /// Nil for non-Aerial, shuffle, mixed, or unsupported native selections.
    let recognizedSelection: AerialSelectionRequest?
}

struct AerialSelectionInspection: Equatable, Sendable {
    let targets: [AerialTargetSelection]

    var rawAssetIDs: Set<String> {
        Set(targets.flatMap(\.rawAssetIDs))
    }

    func matches(_ selection: AerialSelectionRequest) -> Bool {
        !targets.isEmpty && targets.allSatisfy { $0.recognizedSelection == selection }
    }
}
