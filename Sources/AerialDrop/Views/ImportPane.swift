import SwiftUI

struct ImportPane: View {
    let onViewLibrary: () -> Void

    @Environment(AppModel.self) private var model
    @AppStorage(AppPreferences.setWallpaperAfterImportKey) private var setWallpaperAfterImport = true
    @AccessibilityFocusState private var accessibilityStatus: ImportAccessibilityStatus?

    var body: some View {
        @Bindable var model = model
        Group {
            if model.importOutcome != nil {
                importWorkflow(model: model)
            } else {
                switch model.catalogueState {
                case .ready:
                    importWorkflow(model: model)
                case .loading, .unavailable, .unreadable, .importUnverified:
                    CatalogueAccessView(
                        state: model.catalogueState,
                        onOpenSettings: model.openWallpaperSettings,
                        onCheckAgain: { Task { await model.reload() } }
                    )
                }
            }
        }
        .sensoryFeedback(trigger: model.stage) { old, new in
            guard new == .finished, old != .finished else { return nil }
            return importFinishedWithFailure ? .error : .success
        }
        .onChange(of: model.importOutcome) { _, outcome in
            guard outcome != nil else { return }
            accessibilityStatus = .completion
        }
    }

    private func importWorkflow(model: AppModel) -> some View {
        @Bindable var model = model
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let outcome = model.importOutcome {
                    ImportSuccessView(
                        outcome: outcome,
                        onViewLibrary: onViewLibrary,
                        onImportAnother: beginAnotherImport,
                        onOpenWallpaperSettings: model.openWallpaperSettings
                    )
                    .accessibilityFocused($accessibilityStatus, equals: .completion)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Source Video")
                            .font(.headline)

                        ImportSourceView(
                            url: model.selectedVideo,
                            resolution: model.sourceResolution,
                            cropOffset: model.cropOffset,
                            isValid: model.isSelectedVideoValid,
                            preparationError: model.sourcePreparationError,
                            isDisabled: model.isWorking,
                            onChoose: { model.showingFileImporter = true },
                            onRetry: model.retrySelectedVideoPreparation,
                            onDrop: { model.chooseVideo($0) }
                        )
                    }

                    if model.isSelectedVideoValid {
                        ImportSettingsView(
                            title: $model.title,
                            quality: $model.conversionQuality,
                            outputHeightCap: $model.outputHeightCap,
                            cropOffset: $model.cropOffset,
                            sourceResolution: model.sourceResolution,
                            outputSummary: encodedOutputSummary,
                            loopSummary: loopSummary,
                            duplicateTitle: duplicateTitle
                        )
                        .disabled(model.isWorking)
                    }

                    if model.selectedVideo != nil,
                       model.sourcePreparationError == nil,
                       let blocker = model.importBlockerMessage {
                        // Inline reason so a disabled toolbar Import button
                        // is never the only explanation.
                        Label(blocker, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    ImportDetailsView()
                }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.isSelectedVideoValid, model.importOutcome == nil, !model.isWorking {
                ImportActivationView(
                    isEnabled: $setWallpaperAfterImport,
                    canImport: model.canImport,
                    onImport: { model.importSelectedVideo(automaticallyActivate: setWallpaperAfterImport) }
                )
            }
        }
    }

    private var importFinishedWithFailure: Bool {
        model.importOutcome?.requiresAttention ?? false
    }

    /// The encoded frame size and an estimated output size for the 80-second
    /// loop, derived from the same pure functions the pipeline uses, so the
    /// user sees the consequences of the quality/resolution choices in advance.
    /// The trimmed wallpaper name when an existing wallpaper already uses it.
    private var duplicateTitle: String? {
        let clean = model.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        guard model.wallpapers.contains(where: {
            $0.title.localizedCaseInsensitiveCompare(clean) == .orderedSame
        }) else { return nil }
        return clean
    }

    /// Always-visible statement of the 80-second loop contract (trimmed for
    /// long sources, repeated for short ones), so the encode the user is about
    /// to run matches their expectations before it starts.
    private var loopSummary: String {
        loopDescription(sourceDuration: model.sourceDuration)
    }

    private var encodedOutputSummary: String? {
        guard let source = model.sourceResolution else { return nil }
        let options = ConversionOptions(
            cropOffset: model.cropOffset,
            outputHeightCap: model.outputHeightCap,
            quality: model.conversionQuality
        )
        let size = encodedOutputSize(
            sourceSize: source,
            outputHeightCap: options.outputHeightCap
        )
        let megabytes = estimatedAerialOutputBytes(
            sourceSize: source,
            options: options
        ) / 1_000_000
        return "\(Int(size.width)) × \(Int(size.height)) · est. \(megabytes) MB"
    }

    private func beginAnotherImport() {
        model.importOutcome = nil
        model.showingFileImporter = true
    }
}

private enum ImportAccessibilityStatus: Hashable {
    case completion
}

struct ImportActivationView: View {
    @Binding var isEnabled: Bool
    let canImport: Bool
    let onImport: () -> Void

    static func actionTitle(activate: Bool) -> String {
        activate ? "Import & Set Everywhere" : "Import Only"
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Toggle(isOn: $isEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Set as wallpaper after importing")
                        Text(isEnabled ? "Applies to all Spaces and displays." : "Keeps your current wallpaper.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                Spacer(minLength: 0)

                Button(Self.actionTitle(activate: isEnabled), action: onImport)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canImport)
                    .fixedSize()
                    .help(canImport ? "Import the selected video (⌘↩)" : "Enter a wallpaper name before importing")
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity)
        .background(.bar)
    }
}

private struct ImportSourceView: View {
    let url: URL?
    let resolution: CGSize?
    let cropOffset: Double
    let isValid: Bool
    let preparationError: String?
    let isDisabled: Bool
    let onChoose: () -> Void
    let onRetry: () -> Void
    let onDrop: (URL) -> Void

    @State private var hovering = false
    @State private var dropTargeted = false

    var body: some View {
        Group {
            if let url {
                selectedSource(url)
            } else {
                emptySource
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !isDisabled, let first = urls.first else { return false }
            onDrop(first)
            return true
        } isTargeted: { targeted in
            dropTargeted = targeted
        }
    }

    private var emptySource: some View {
        Button(action: onChoose) {
            VStack(spacing: 10) {
                Image(systemName: "film.stack")
                    .font(.title)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.tint)

                Text("Choose or drop a video")
                    .font(.headline)

                Text("MP4 or MOV · Framed to 16:9 · Your source file is never modified")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(dropTargeted || hovering ? Color.accentColor.opacity(0.07) : Color(nsColor: .controlBackgroundColor))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    dropTargeted || hovering ? Color.accentColor : Color(nsColor: .separatorColor),
                    style: StrokeStyle(lineWidth: dropTargeted ? 2 : 1, dash: [6])
                )
        }
        .onHover { hovering = $0 }
        .accessibilityHint("Opens a file chooser for an MP4 or MOV video")
    }

    private func selectedSource(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VideoPreview(
                url: url,
                resolution: resolution,
                cropOffset: cropOffset,
                isDisabled: isDisabled,
                onReplace: onChoose
            )
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.5)
            }

            if let resolution, isNarrowerThan16By9(resolution) {
                // The encode's 16:9 window is always vertically centered and
                // the pan is horizontal-only; state that AND the remedy,
                // instead of leaving the darkened mask to imply hidden control.
                Text("Cropped to a centered 16:9 window. Pre-crop the video to 16:9 to control what is kept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.lastPathComponent)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let preparationError {
                        Label(preparationError, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if isValid {
                        Label("Ready to configure", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Preparing video…")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                HStack(spacing: 8) {
                    if preparationError != nil {
                        Button("Try Again", systemImage: "arrow.clockwise", action: onRetry)
                            .disabled(isDisabled)
                    }
                    Button("Replace…", systemImage: "arrow.triangle.2.circlepath", action: onChoose)
                        .disabled(isDisabled)
                }
            }
        }
    }
}

private struct ImportSettingsView: View {
    @Binding var title: String
    @Binding var quality: ConversionOptions.Quality
    @Binding var outputHeightCap: Int?
    @Binding var cropOffset: Double

    let sourceResolution: CGSize?
    let outputSummary: String?
    let loopSummary: String
    let duplicateTitle: String?

    @FocusState private var nameIsFocused: Bool

    var body: some View {
        GroupBox("Wallpaper Details") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    settingLabel("Name")
                    TextField("Enter a wallpaper name", text: $title)
                        .focused($nameIsFocused)
                        .onSubmit { nameIsFocused = false }
                }

                GridRow {
                    settingLabel("Quality")
                    Picker("Quality", selection: $quality) {
                        Text("Standard").tag(ConversionOptions.Quality.standard)
                        Text("High").tag(ConversionOptions.Quality.high)
                        Text("Maximum").tag(ConversionOptions.Quality.maximum)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                GridRow {
                    settingLabel("Resolution")
                    Picker("Output resolution", selection: $outputHeightCap) {
                        Text("Original").tag(Int?.none)
                        ForEach(availableHeightCaps, id: \.self) { cap in
                            Text("\(cap)p").tag(Int?.some(cap))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240, alignment: .leading)
                }

                if let outputSummary {
                    GridRow {
                        settingLabel("Output")
                        Text(outputSummary)
                    }
                }

                GridRow {
                    settingLabel("Loop")
                    Text(loopSummary)
                }

                if isWiderSource {
                    GridRow(alignment: .top) {
                        settingLabel("Crop")
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("Crop position", selection: cropPreset) {
                                Text("Left").tag(0.0)
                                Text("Center").tag(0.5)
                                Text("Right").tag(1.0)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()

                            Slider(value: $cropOffset, in: 0...1)
                                .accessibilityLabel("Crop position")
                                .accessibilityValue(cropPositionAccessibilityValue(cropOffset))
                                .help("Position of the visible 16:9 window")
                        }
                    }
                }
            }
            .padding(8)

            if let duplicateTitle {
                Label(
                    "A wallpaper named “\(duplicateTitle)” already exists. Importing will create a duplicate.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
    }

    private var isWiderSource: Bool {
        guard let sourceResolution else { return false }
        return isWiderThan16By9(sourceResolution)
    }

    private var cropPreset: Binding<Double> {
        Binding(
            get: {
                let nearest = nearestCropPreset(cropOffset)
                if abs(cropOffset - nearest) <= 0.05 { return nearest }
                return -1 // between presets: no segment highlighted
            },
            set: { cropOffset = $0 }
        )
    }

    private var availableHeightCaps: [Int] {
        guard let sourceResolution else { return [] }
        return [2160, 1440, 1080].filter {
            CGFloat($0) < naturalWindowHeight(sourceSize: sourceResolution)
        }
    }

    private func settingLabel(_ title: String) -> some View {
        Text(title)
            .foregroundStyle(.secondary)
            .frame(width: 82, alignment: .trailing)
            .gridColumnAlignment(.trailing)
    }
}

private struct ImportSuccessView: View {
    let outcome: ImportOutcome
    let onViewLibrary: () -> Void
    let onImportAnother: () -> Void
    let onOpenWallpaperSettings: () -> Void

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: outcome.requiresAttention
                        ? "exclamationmark.circle.fill"
                        : "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(outcome.requiresAttention ? Color.orange : Color.green)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(outcome.completionTitle)
                            .font(.headline)
                        Text(outcome.completionMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Spacer()

                    Button("Open Wallpaper Settings", systemImage: "photo", action: onOpenWallpaperSettings)
                    Button("Import Another", systemImage: "plus", action: onImportAnother)
                    Button("View in Library", systemImage: "photo.on.rectangle.angled", action: onViewLibrary)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(outcome.accessibilityAnnouncement)
    }
}

private extension ImportOutcome {
    var requiresAttention: Bool {
        activationResult == .activationFailed || activationResult == .compatibilityNeedsAttention
    }

    var completionTitle: String {
        switch activationResult {
        case .activatedEverywhere:
            "Imported and Selected as Wallpaper"
        case .installedOnly:
            "Imported Without Changing Wallpaper"
        case .recovered:
            "Import Found in Library"
        case .activationFailed:
            "Imported; Activation Needs Attention"
        case .compatibilityNeedsAttention:
            "Imported; Catalogue Needs Attention"
        }
    }

    var completionMessage: String {
        switch activationResult {
        case .activatedEverywhere:
            "“\(wallpaper.title)” was selected for all Spaces and displays. Check Wallpaper Settings to confirm it appears."
        case .installedOnly:
            "“\(wallpaper.title)” was added to the wallpaper catalogue. Your current wallpaper was not changed."
        case .recovered:
            "“\(wallpaper.title)” was saved before verification stopped. Your wallpaper was left unchanged. Open Library to apply it."
        case .activationFailed:
            "“\(wallpaper.title)” was installed, but could not be applied. You can retry from the recovery alert or Library."
        case .compatibilityNeedsAttention:
            "“\(wallpaper.title)” was installed, but its catalogue needs attention. Use Repair Catalogue Compatibility in Maintenance."
        }
    }

    var accessibilityAnnouncement: String {
        "\(completionTitle). \(completionMessage)"
    }
}

private struct ImportDetailsView: View {
    @State private var expanded = false

    var body: some View {
        DisclosureGroup("How AerialDrop installs this wallpaper", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Builds an 80-second, 30 fps HEVC Main10 stream", systemImage: "film")
                Label("Creates a Tahoe-compatible HEIF preview", systemImage: "photo")
                Label("Creates a backup before every catalogue change", systemImage: "doc.badge.gearshape")
                Label("Adds the result to the native Aerial catalogue", systemImage: "rectangle.stack")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.top, 8)
        }
        .font(.callout)
    }
}
