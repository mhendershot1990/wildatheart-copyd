import LibraryKit
import SwiftUI

/// The top persistent pane (library name, "Offload…" button, active-job
/// indicator, and the tab switcher) plus whichever tab's content is showing
/// below it. The top pane itself never changes across tabs.
struct ShellView: View {
    @Environment(AppModel.self) private var model

    /// Lives for as long as a library is open (independent of which tab is
    /// selected) so the top bar's compact "N job(s)" indicator stays live
    /// even while the Transfer tab — which owns its own, tab-scoped
    /// `TransferViewModel` — isn't on screen.
    @State private var activeJobsIndicator = LiveQuery<[CopyJobRecord]>()

    var body: some View {
        VStack(spacing: 0) {
            TopBar(activeJobsIndicator: activeJobsIndicator)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear(perform: startObserving)
        .onDisappear { activeJobsIndicator.stop() }
        .sheet(isPresented: Bindable(model).showNewOffloadSheet) {
            NewOffloadSheet()
        }
        .alert(
            "Jobs Were Interrupted",
            isPresented: interruptedPromptPresented
        ) {
            Button("Resume All") { model.resumeAllInterruptedJobs() }
            Button("Later", role: .cancel) { model.dismissInterruptedJobsPrompt() }
        } message: {
            Text(
                "\(model.interruptedJobIds.count) job\(model.interruptedJobIds.count == 1 ? "" : "s") " +
                "didn't finish before the app last closed. Resume now?"
            )
        }
        .alert(
            "Volume Removed",
            isPresented: suspendedNoticePresented
        ) {
            Button("OK", role: .cancel) { model.volumeMonitor?.dismissSuspendedNotice() }
        } message: {
            if let notice = model.volumeMonitor?.suspendedNotice {
                Text("Volume \"\(notice.volumeName)\" was removed — \"\(notice.jobLabel)\" was suspended.")
            }
        }
        .alert(
            "Volume Reconnected",
            isPresented: reconnectPromptPresented
        ) {
            Button("Resume") { model.volumeMonitor?.resumePromptedJob() }
            Button("Later", role: .cancel) { model.volumeMonitor?.dismissReconnectPrompt() }
        } message: {
            if let prompt = model.volumeMonitor?.reconnectPrompt {
                Text("Volume \"\(prompt.volumeName)\" reconnected. Resume \"\(prompt.jobLabel)\"?")
            }
        }
        .alert(
            "Camera Card Detected",
            isPresented: cardOfferPresented
        ) {
            Button("Offload…") { presentCardOffloadSheet() }
            Button("Ignore", role: .cancel) { model.volumeMonitor?.dismissCardOffer(ignore: true) }
        } message: {
            if let offer = model.volumeMonitor?.cardOffer {
                Text(
                    "Camera card detected: \(offer.volumeName) (\(Self.vendorLabel(offer.vendor)), " +
                    "Reel \(offer.reelName ?? "unknown")). Offload now?"
                )
            }
        }
    }

    /// V2-M7 §2: pre-fills `NewOffloadSheet`'s source with the just-detected
    /// card before presenting it — `dismissCardOffer(ignore: false)` clears
    /// the offer without recording it as ignored, since the user is taking
    /// the action the offer was for, not dismissing it.
    private func presentCardOffloadSheet() {
        guard let offer = model.volumeMonitor?.cardOffer else { return }
        model.prefilledOffloadSource = offer.volumeURL
        model.volumeMonitor?.dismissCardOffer(ignore: false)
        model.showNewOffloadSheet = true
    }

    private static func vendorLabel(_ vendor: CameraVendor?) -> String {
        switch vendor {
        case .red: return "RED"
        case .arri: return "ARRI"
        case .sony: return "Sony"
        case .blackmagic: return "Blackmagic"
        case .dji: return "DJI"
        case nil: return "Unknown"
        }
    }

    private var interruptedPromptPresented: Binding<Bool> {
        Binding(
            get: { !model.interruptedJobIds.isEmpty },
            set: { isPresented in if !isPresented { model.dismissInterruptedJobsPrompt() } }
        )
    }

    private var suspendedNoticePresented: Binding<Bool> {
        Binding(
            get: { model.volumeMonitor?.suspendedNotice != nil },
            set: { isPresented in if !isPresented { model.volumeMonitor?.dismissSuspendedNotice() } }
        )
    }

    private var reconnectPromptPresented: Binding<Bool> {
        Binding(
            get: { model.volumeMonitor?.reconnectPrompt != nil },
            set: { isPresented in if !isPresented { model.volumeMonitor?.dismissReconnectPrompt() } }
        )
    }

    private var cardOfferPresented: Binding<Bool> {
        Binding(
            get: { model.volumeMonitor?.cardOffer != nil },
            // A dismissal that isn't via the explicit "Ignore" button (e.g.
            // clicking away) is treated the same as "Later" elsewhere in this
            // view — it does NOT record the card as ignored, so re-mounting
            // the same card still re-offers it.
            set: { isPresented in if !isPresented { model.volumeMonitor?.dismissCardOffer(ignore: false) } }
        )
    }

    private func startObserving() {
        guard let bundle = model.bundle, let queries = model.queries else { return }
        activeJobsIndicator.start(queries.observeActiveJobs(), in: bundle.dbPool) { model.presentError($0) }
    }

    @ViewBuilder
    private var content: some View {
        switch model.selectedTab {
        case .library:
            ProjectLibraryView()
        case .transfer:
            TransferView()
        }
    }
}

private struct TopBar: View {
    @Environment(AppModel.self) private var model
    let activeJobsIndicator: LiveQuery<[CopyJobRecord]>

    var body: some View {
        HStack(spacing: 12) {
            Text(model.libraryName)
                .font(.headline)

            Button("Offload…") { model.showNewOffloadSheet = true }
                .disabled(model.queries == nil || model.engine == nil)

            let runningCount = (activeJobsIndicator.value ?? []).filter { $0.state == .running }.count
            if runningCount > 0 {
                Button {
                    model.selectedTab = .transfer
                } label: {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("\(runningCount) job\(runningCount == 1 ? "" : "s")")
                    }
                }
                .buttonStyle(.plain)
            }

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
