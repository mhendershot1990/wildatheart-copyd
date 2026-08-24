import LibraryKit
import SwiftUI

/// Small colored capsule for a job's `JobState` — shared by the active-jobs
/// row, the history row, and the job-detail pane.
///
/// V2-M9: the body is now just `StatusBadge` (see `DesignSystem/Components.swift`)
/// — this type is kept as a thin, name-stable wrapper so none of its call
/// sites needed to change.
struct JobStateBadge: View {
    let state: JobState

    var body: some View {
        StatusBadge(jobState: state)
    }
}

/// V2-M5: same small colored capsule, for a single `copyDestination`'s
/// settled `DestinationStatus` — `JobDetailPane`'s destination rows.
///
/// V2-M9: also just `StatusBadge` now — same thin-wrapper reasoning as
/// `JobStateBadge` above.
struct DestinationStatusBadge: View {
    let status: DestinationStatus

    var body: some View {
        StatusBadge(destinationStatus: status)
    }
}
