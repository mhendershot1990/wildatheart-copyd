import LibraryKit
import SwiftUI

/// V2-M9: shared chrome pieces built on `Theme`'s tokens. Scope for this
/// milestone is layout/chrome only — these are used in the places this
/// milestone already touches (the top bar, pane scaffolding); sweeping every
/// row/table/sheet onto them is the next milestone.

// MARK: - PaneHeader

/// A pane's top label row: an uppercase, letter-spaced title in
/// `textSecondary`, a fixed 28pt height, `Theme.s3` horizontal padding, an
/// optional trailing accessory, and a hairline bottom rule.
struct PaneHeader<Trailing: View>: View {
    private let title: String
    private let trailing: Trailing

    init(title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Theme.s2) {
            Text(title)
                .font(Theme.paneHeader)
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, Theme.s3)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.strokeDivider).frame(height: 1)
        }
    }
}

extension PaneHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

// MARK: - StatusBadge

/// One capsule badge implementation for every job/destination status in the
/// app, replacing the previously-duplicated `JobStateBadge` /
/// `DestinationStatusBadge` bodies. Those two types are kept (see
/// `JobStateBadge.swift`) as thin wrappers over this, so existing call sites
/// (`JobStateBadge(state:)`, `DestinationStatusBadge(status:)`) need no
/// changes.
struct StatusBadge: View {
    let label: String
    let color: Color

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, Theme.s2)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

extension StatusBadge {
    /// Per spec: completed -> `statusVerified` (green), failed ->
    /// `statusFailed` (red), cancelled -> `statusNeutral` (gray). The
    /// non-terminal states get a reasonable mapping of their own — not
    /// spec'd, simplest choice noted here rather than leaving them uncolored.
    init(jobState: JobState) {
        switch jobState {
        case .scheduled: self.init(label: "Scheduled", color: Theme.statusNeutral)
        case .running: self.init(label: "Running", color: Theme.statusRunning)
        case .paused: self.init(label: "Paused", color: Theme.statusPaused)
        case .suspended: self.init(label: "Suspending…", color: Theme.statusPaused)
        case .cancelled: self.init(label: "Cancelled", color: Theme.statusNeutral)
        case .failed: self.init(label: "Failed", color: Theme.statusFailed)
        case .completed: self.init(label: "Completed", color: Theme.statusVerified)
        }
    }

    init(destinationStatus: DestinationStatus) {
        switch destinationStatus {
        case .pending: self.init(label: "Pending", color: Theme.statusNeutral)
        case .completed: self.init(label: "Completed", color: Theme.statusVerified)
        case .failed: self.init(label: "Failed", color: Theme.statusFailed)
        }
    }
}

// MARK: - AccentProgressBar

/// A slim 4pt-tall progress track: a 10%-white background capsule with an
/// accent-filled capsule over the top for `value`'s fraction (0...1, clamped).
struct AccentProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1))
                Capsule().fill(Theme.accent).frame(width: geometry.size.width * clampedFraction)
            }
        }
        .frame(height: 4)
    }

    private var clampedFraction: CGFloat {
        CGFloat(min(max(value, 0), 1))
    }
}

// MARK: - View extensions

extension View {
    /// Fills the view with `Theme.bgPanel` — the standard background for a
    /// sidebar/list pane.
    func panelBackground() -> some View {
        background(Theme.bgPanel)
    }

    /// A raised surface: `Theme.bgElevated` behind a `Theme.rMed`-rounded
    /// rectangle, for cards/toolbars sitting above a panel.
    func elevatedCard() -> some View {
        background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.rMed))
    }
}
