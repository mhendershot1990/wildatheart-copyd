import SwiftUI

/// Shown when no library is open: create/open actions plus a recents list.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text("Offload")
                    .font(.system(size: 34, weight: .bold))
                Text("Open or create a library to get started.")
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button("Create Library…") { model.presentCreatePanel() }
                    .buttonStyle(.borderedProminent)
                Button("Open Library…") { model.presentOpenPanel() }
            }

            if !model.recentLibraries.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Recent Libraries")
                        .font(.headline)
                    ForEach(model.recentLibraries, id: \.self) { path in
                        Button {
                            model.open(path: path)
                        } label: {
                            Text(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
                .frame(maxWidth: 420)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
