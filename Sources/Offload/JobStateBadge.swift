import LibraryKit
import SwiftUI

/// Small colored capsule for a job's `JobState` — shared by the active-jobs
/// row, the history row, and the job-detail pane.
struct JobStateBadge: View {
    let state: JobState

    var body: some View {
        Text(label)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch state {
        case .scheduled: return "Scheduled"
        case .running: return "Running"
        case .paused: return "Paused"
        case .suspended: return "Suspending…"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        case .completed: return "Completed"
        }
    }

    /// Per spec: completed green / failed red / cancelled gray. The
    /// non-terminal states get a reasonable color of their own — not spec'd,
    /// simplest choice noted here rather than leaving them un-colored.
    private var color: Color {
        switch state {
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .gray
        case .running: return .blue
        case .paused: return .orange
        case .suspended: return .orange
        case .scheduled: return .gray
        }
    }
}

/// V2-M5: same small colored capsule, for a single `copyDestination`'s
/// settled `DestinationStatus` — `JobDetailPane`'s destination rows.
struct DestinationStatusBadge: View {
    let status: DestinationStatus

    var body: some View {
        Text(label)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch status {
        case .pending: return "Pending"
        case .completed: return "Completed"
        case .failed: return "Failed"
        }
    }

    private var color: Color {
        switch status {
        case .completed: return .green
        case .failed: return .red
        case .pending: return .gray
        }
    }
}
