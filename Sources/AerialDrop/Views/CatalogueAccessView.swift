import SwiftUI

struct CatalogueAccessView: View {
    let state: CatalogueState
    let onOpenSettings: () -> Void
    let onCheckAgain: () -> Void

    @ViewBuilder
    var body: some View {
        switch state {
        case .loading:
            VStack(spacing: 10) {
                ProgressView()
                Text("Checking the Aerial catalogue…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)

        case .unavailable(let message):
            ContentUnavailableView {
                Label("Set Up Apple Aerials", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Open Wallpaper Settings", systemImage: "photo", action: onOpenSettings)
                    .buttonStyle(.borderedProminent)

                Button("Check Again", systemImage: "arrow.clockwise", action: onCheckAgain)
            }

        case .unreadable(let message):
            ContentUnavailableView {
                Label("Couldn’t Read Library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry", systemImage: "arrow.clockwise", action: onCheckAgain)
                    .buttonStyle(.borderedProminent)
            }

        case .importUnverified(let message):
            ContentUnavailableView {
                Label("Import Status Unknown", systemImage: "questionmark.folder")
            } description: {
                Text("Your video may already be saved. Check the catalogue before importing again. Your files and safety backup were kept.\n\n\(message)")
            } actions: {
                Button("Check Import Status", systemImage: "arrow.clockwise", action: onCheckAgain)
                    .buttonStyle(.borderedProminent)
            }

        case .ready:
            EmptyView()
        }
    }
}
