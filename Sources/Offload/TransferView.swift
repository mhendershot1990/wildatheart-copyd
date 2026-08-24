import AppKit
import CopyEngineKit
import SwiftUI

/// The "Transfer view" tab: a top toolbar row, a left column (active jobs
/// over history), and a right detail pane for whichever job is selected in
/// either list.
///
/// Deviation: `VSplitView` nested inside `HSplitView`, matching
/// `ProjectLibraryView`'s existing choice of plain SwiftUI split views over
/// an `NSSplitView`-backed representable — same reasoning, simplest option
/// that still gives native drag-resizing.
struct TransferView: View {
    @Environment(AppModel.self) private var model
    @State private var viewModel = TransferViewModel()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                VSplitView {
                    ActiveJobsPane(viewModel: viewModel)
                        .frame(minHeight: 160, idealHeight: 320)
                    JobHistoryPane(viewModel: viewModel)
                        .frame(minHeight: 120, idealHeight: 240)
                }
                .frame(minWidth: 320, idealWidth: 420)

                JobDetailPane(viewModel: viewModel)
                    .frame(minWidth: 360)
            }
        }
        .onAppear { viewModel.start(model: model) }
        .onDisappear { viewModel.stop() }
    }

    /// V2-M4: "Verify MHL…" — picks either an `ascmhl` folder (or a folder
    /// containing one) or a legacy `.mhl` file, and creates + starts a
    /// `.mhlVerify` job checking files on disk against it.
    private var toolbar: some View {
        HStack {
            Button("Verify MHL…") { verifyAgainstMHL() }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func verifyAgainstMHL() {
        guard let engine = model.engine else { return }

        let panel = NSOpenPanel()
        panel.title = "Verify Against MHL"
        panel.message = "Choose an ascmhl folder (or its parent) or a legacy .mhl file."
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        // `.mhl` isn't a registered UTType this app owns, so leave
        // `allowedContentTypes` unset (any file selectable) — the engine
        // itself validates/throws on an unrecognized manifest.
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let label = "Verify \(url.deletingPathExtension().lastPathComponent) \(Self.dateStamp())"
        Task {
            do {
                let jobId = try await engine.createMHLVerifyJob(manifestURL: url, label: label)
                try await engine.start(jobId: jobId)
                model.selectedTab = .transfer
                viewModel.selectedJobId = jobId
            } catch {
                model.presentError(error)
            }
        }
    }

    private static func dateStamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date())
    }
}
