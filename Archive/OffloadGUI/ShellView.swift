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

/// V2-M9: 44pt fixed-height chrome on `Theme.bgElevated` with a 1pt bottom
/// `strokeDivider` rule (replacing the previous implicit-height `HStack` +
/// bare `Divider()`). The tab switcher moved from a fixed-280pt segmented
/// `Picker` to a pair of underline-style text buttons (`TabSwitcher` below)
/// that size to their own content instead of a hardcoded width — an
/// aesthetic call in the direction of Resolve/Silverstack-style tab chrome
/// rather than a stock macOS control.
private struct TopBar: View {
    @Environment(AppModel.self) private var model
    let activeJobsIndicator: LiveQuery<[CopyJobRecord]>

    var body: some View {
        HStack(spacing: Theme.s3) {
            Image(systemName: "sdcard.fill")
                .foregroundStyle(Theme.accent)
            Text(model.libraryName)
                .font(Theme.rowTitle)
                .foregroundStyle(Theme.textPrimary)

            Button("Offload…") { model.showNewOffloadSheet = true }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(model.queries == nil || model.engine == nil)

            let runningCount = (activeJobsIndicator.value ?? []).filter { $0.state == .running }.count
            if runningCount > 0 {
                Button {
                    model.selectedTab = .transfer
                } label: {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small).tint(Theme.accent)
                        Text("\(runningCount) job\(runningCount == 1 ? "" : "s")")
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .buttonStyle(.plain)
            }

            Spacer()

            TabSwitcher()
        }
        .padding(.horizontal, Theme.s3)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .background(Theme.bgElevated)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.strokeDivider).frame(height: 1)
        }
    }
}

/// The `AppTab` switcher: one text button per tab, active tab in
/// `textPrimary` with a 2pt accent underline, inactive in `textSecondary` —
/// no fixed width, unlike the segmented `Picker` it replaced.
private struct TabSwitcher: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Theme.s4) {
            ForEach(AppTab.allCases) { tab in
                TabSwitcherButton(
                    title: Self.shortLabel(tab),
                    isActive: model.selectedTab == tab
                ) {
                    model.selectedTab = tab
                }
            }
        }
    }

    /// `AppTab.rawValue` ("Project Library" / "Transfer View") is the
    /// File-menu-era long form still used elsewhere (e.g. `Identifiable`'s
    /// `id`) — this tab switcher wants the shorter "Library"/"Transfer"
    /// labels the client's mock uses instead, without changing `AppTab`
    /// itself (out of this milestone's touched-files scope).
    private static func shortLabel(_ tab: AppTab) -> String {
        switch tab {
        case .library: return "Library"
        case .transfer: return "Transfer"
        }
    }
}

private struct TabSwitcherButton: View {
    let title: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Text(title)
                    .font(Theme.rowTitle)
                    .foregroundStyle(isActive ? Theme.textPrimary : Theme.textSecondary)
                Rectangle()
                    .fill(isActive ? Theme.accent : Color.clear)
                    .frame(height: 2)
            }
        }
        .buttonStyle(.plain)
    }
}
