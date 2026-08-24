import AppKit
import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

/// V2-M7: watches for jobs that just reached a terminal state
/// (`.completed`/`.failed`) while this library is open, and:
/// - §1 ejects a job's source volume if `ejectSourceWhenDone` was set on it
///   and the source is (still) a mounted volume root;
/// - §3 posts a `JobNotifier` notification, honoring `AppSettings`'
///   `notifyOnCompleted`/`notifyOnFailed` toggles.
///
/// Design note (simplest correct, per the milestone): `CopyEngine` has no
/// job-completion callback API. This observes `LibraryQueries.
/// observeJobHistory` — the same query `TransferViewModel` already uses for
/// its (Transfer-tab-scoped) history list — independently, at the
/// `AppModel` level, so eject/notify fire whether or not the Transfer tab
/// happens to be showing. A job's `.suspended` transition (volume loss) has
/// its own, more precise hook already in `VolumeMonitor` (the exact unmount
/// handler that causes it) — see `VolumeMonitor.handleUnmount` — so that
/// path posts its own notification directly rather than being rediscovered
/// here via polling a table `.suspended` jobs never even appear in.
///
/// Owned by `AppModel` for the lifetime of the open library, same lifecycle
/// as `VolumeMonitor`/`ThumbnailService`.
@MainActor
final class JobTransitionWatcher {
    private let queries: LibraryQueries
    private let notifier: JobNotifier
    private let onEjectFailure: (String) -> Void

    private var cancellable: AnyDatabaseCancellable?
    private var knownJobIds: Set<String> = []
    private var isFirstSnapshot = true
    /// Guards against ejecting the same job's source twice in one session —
    /// per the milestone's explicit "track ejected job ids in-session" note.
    private var ejectedJobIds: Set<String> = []

    init(queries: LibraryQueries, notifier: JobNotifier, onEjectFailure: @escaping (String) -> Void) {
        self.queries = queries
        self.notifier = notifier
        self.onEjectFailure = onEjectFailure
    }

    func start(dbPool: DatabasePool) {
        cancellable = queries.observeJobHistory(limit: 50).start(
            in: dbPool,
            onError: { _ in },
            onChange: { [weak self] jobs in self?.handle(jobs) }
        )
    }

    func stop() {
        cancellable?.cancel()
        cancellable = nil
    }

    private func handle(_ jobs: [CopyJobRecord]) {
        defer { knownJobIds = Set(jobs.map(\.id)) }

        // Seed only, on the very first callback — a library that already has
        // finished jobs when it's opened must never eject/notify for work
        // that finished in some earlier session.
        guard !isFirstSnapshot else {
            isFirstSnapshot = false
            return
        }

        for job in jobs where !knownJobIds.contains(job.id) {
            switch job.state {
            case .completed:
                if AppSettings.shared.notifyOnCompleted {
                    notifier.post(title: "Offload Complete", body: job.label)
                }
                if job.ejectSourceWhenDone {
                    ejectSourceIfNeeded(for: job)
                }
            case .failed:
                if AppSettings.shared.notifyOnFailed {
                    notifier.post(
                        title: "Offload Failed",
                        body: "\(job.label): \(job.errorSummary ?? "one or more files failed")"
                    )
                }
            case .scheduled, .running, .paused, .suspended, .cancelled:
                break
            }
        }
    }

    private func ejectSourceIfNeeded(for job: CopyJobRecord) {
        guard !ejectedJobIds.contains(job.id) else { return }
        ejectedJobIds.insert(job.id)
        guard Self.isMountedVolumeRoot(path: job.sourcePath) else { return }

        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: job.sourcePath))
        } catch {
            onEjectFailure("Couldn't eject the source volume for \"\(job.label)\": \(error.localizedDescription)")
        }
    }

    private static func isMountedVolumeRoot(path: String) -> Bool {
        let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]
        ) ?? []
        return mounted.contains { $0.standardizedFileURL.path == standardizedPath }
    }
}
