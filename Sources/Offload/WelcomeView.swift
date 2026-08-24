import SwiftUI

/// Shown when no library is open: create/open actions plus a recents list.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: Theme.s5) {
            VStack(spacing: Theme.s2) {
                Image(systemName: "sdcard.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(Theme.accent)
                Text("Offload")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Open or create a library to get started.")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }

            HStack(spacing: Theme.s3) {
                Button("Create Library…") { model.presentCreatePanel() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                Button("Open Library…") { model.presentOpenPanel() }
                    .buttonStyle(.bordered)
            }

            if !model.recentLibraries.isEmpty {
                VStack(alignment: .leading, spacing: Theme.s2) {
                    Text("Recent Libraries")
                        .font(Theme.paneHeader)
                        .textCase(.uppercase)
                        .tracking(0.6)
                        .foregroundStyle(Theme.textSecondary)
                    ForEach(model.recentLibraries, id: \.self) { path in
                        RecentLibraryRow(path: path) { model.open(path: path) }
                    }
                }
                .padding(Theme.s3)
                .frame(maxWidth: 420)
                .background(Theme.bgPanel, in: RoundedRectangle(cornerRadius: Theme.rLarge))
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bgBase)
    }
}

/// A hoverable recent-library row: `elevatedCard()`'s base surface, brightened
/// slightly on hover via an accent-tinted overlay (there's no token for a
/// hover state specifically, so this reuses `Theme.selection` at a lower
/// opacity rather than introducing a new color literal).
private struct RecentLibraryRow: View {
    let path: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.s2) {
                Image(systemName: "sdcard")
                    .foregroundStyle(Theme.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
                        .font(Theme.rowTitle)
                        .foregroundStyle(Theme.textPrimary)
                    Text(path)
                        .font(Theme.meta)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.s3)
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: Theme.rMed)
                .fill(Theme.bgElevated)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.rMed)
                        .fill(isHovering ? Theme.selection : Color.clear)
                )
        )
        .onHover { isHovering = $0 }
    }
}
