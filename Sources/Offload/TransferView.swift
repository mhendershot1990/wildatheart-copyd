import AppKit
import CopyEngineKit
import LibraryKit
import SwiftUI

/// The "Transfer view" tab: a top toolbar row, a left column (active jobs
/// over history), and a right detail pane for whichever job is selected in
/// either list.
///
/// V2-M9: the split geometry is now `ProportionalHSplit`/`ProportionalVSplit`
/// (replacing the previous plain `HSplitView`/`VSplitView` nesting) with
/// persisted fractions, matching `ProjectLibraryView`'s M9 rework — see that
/// file's doc comment for why. The outer H-split is `[0.6, 0.4]`
/// (left column / detail pane); the left column's own V-split
/// (active jobs / history) is `[0.5, 0.5]`.
///
/// Aesthetic call: the "Verify MHL…" toolbar stays here rather than moving
/// into `ShellView`'s top bar. Relocating it would mean threading this tab's
/// `TransferViewModel` (which owns `selectedJobId`, set here after starting
/// the verify job) up into the tab-agnostic `ShellView`/`TopBar`, just to
/// conditionally show one button — more cross-component coupling than the
/// milestone's layout/chrome scope calls for. It gets the same
/// `Theme.bgElevated`/`strokeDivider` treatment as the top bar instead, so it
/// still reads as part of the app's restyled chrome.
struct TransferView: View {
    @Environment(AppModel.self) private var model
    @State private var viewModel = TransferViewModel()

    @AppStorage("transfer.splitFractions.h") private var storedHFractions = Self.defaultHFractionsString
    @AppStorage("transfer.splitFractions.v") private var storedVFractions = Self.defaultVFractionsString

    private static let defaultHFractions: [CGFloat] = [0.6, 0.4]
    private static let defaultVFractions: [CGFloat] = [0.5, 0.5]
    private static let defaultHFractionsString = SplitFractionsCodec.encode(defaultHFractions)
    private static let defaultVFractionsString = SplitFractionsCodec.encode(defaultVFractions)

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ProportionalHSplit(
                fractions: splitFractionsBinding(stored: $storedHFractions, default: Self.defaultHFractions),
                minPoints: [320, 300],
                maxFraction: [nil, nil],
                panes: [
                    AnyView(leftColumn),
                    AnyView(JobDetailPane(viewModel: viewModel)),
                ]
            )
        }
        .onAppear { viewModel.start(model: model) }
        .onDisappear { viewModel.stop() }
    }

    private var leftColumn: some View {
        ProportionalVSplit(
            fractions: splitFractionsBinding(stored: $storedVFractions, default: Self.defaultVFractions),
            minPoints: [140, 140],
            maxFraction: [nil, nil],
            panes: [
                AnyView(ActiveJobsPane(viewModel: viewModel)),
                AnyView(JobHistoryPane(viewModel: viewModel)),
            ]
        )
    }

    /// V2-M4: "Verify MHL…" — picks either an `ascmhl` folder (or a folder
    /// containing one) or a legacy `.mhl` file, and creates + starts a
    /// `.mhlVerify` job checking files on disk against it.
    private var toolbar: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Verify MHL…") { verifyAgainstMHL() }
                Spacer()
            }
            .padding(.horizontal, Theme.s3)
            .padding(.vertical, Theme.s2)
            .frame(maxWidth: .infinity)
            .background(Theme.bgElevated)

            Rectangle().fill(Theme.strokeDivider).frame(height: 1)
        }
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
