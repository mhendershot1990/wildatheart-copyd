import SwiftUI

/// The top persistent pane (library name, "Offload…" stub button, active-job
/// progress placeholder, and the tab switcher) plus whichever tab's content
/// is showing below it. The top pane itself never changes across tabs.
struct ShellView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            TopBar()
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.selectedTab {
        case .library:
            ProjectLibraryView()
        case .transfer:
            Text("Transfer view — Milestone 7")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct TopBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Text(model.libraryName)
                .font(.headline)

            Button("Offload…") {}
                .disabled(true)
                .help("Coming in Transfer view")

            // Compact active-job progress placeholder — wired up in a later
            // milestone once the engine is connected to the UI.
            EmptyView()

            Spacer()

            Picker("Tab", selection: Bindable(model).selectedTab) {
                ForEach(AppTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 280)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
