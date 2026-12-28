struct WallpaperActionAvailability {
    let videoExists: Bool
    let thumbnailExists: Bool
    /// Includes every member protected by an active Day/Night pair.
    let isActive: Bool
    /// Whether this card's activation would repeat the verified selection.
    let isAlreadySelected: Bool
    let isSelectionStatusUnknown: Bool
    let isWorking: Bool

    init(wallpaper: ManagedWallpaper, isActive: Bool, isAlreadySelected: Bool,
         isSelectionStatusUnknown: Bool, isWorking: Bool) {
        videoExists = wallpaper.videoExists
        thumbnailExists = wallpaper.thumbnailExists
        self.isActive = isActive
        self.isAlreadySelected = isAlreadySelected
        self.isSelectionStatusUnknown = isSelectionStatusUnknown
        self.isWorking = isWorking
    }

    var missingMediaLabel: String? {
        if !videoExists { return "Video missing" }
        if !thumbnailExists { return "Preview file missing" }
        return nil
    }

    var missingMediaHelp: String? {
        missingMediaLabel.map { "\($0). Reimport the original video to create a new Library entry." }
    }

    var canSetAsWallpaper: Bool {
        missingMediaLabel == nil && !isAlreadySelected && !isWorking
    }

    var canRename: Bool {
        missingMediaLabel == nil && !isWorking
    }

    var canRemove: Bool {
        (!isActive || isSelectionStatusUnknown) && !isWorking
    }

    var setWallpaperHelp: String {
        if let missingMediaHelp { return missingMediaHelp }
        if isAlreadySelected {
            return "This wallpaper is already active"
        }
        if isWorking {
            return "Wait for the current operation to finish"
        }
        return "Apply this wallpaper across all Spaces and displays"
    }

    var renameHelp: String {
        missingMediaHelp ?? (isWorking ? "Wait for the current operation to finish" : "Rename this wallpaper")
    }

    var removeHelp: String {
        if isSelectionStatusUnknown {
            return "Check the active wallpaper before removal"
        }
        if isActive {
            return "Choose a different wallpaper before removing this one"
        }
        if isWorking {
            return "Wait for the current operation to finish"
        }
        return "Remove this wallpaper"
    }
}
