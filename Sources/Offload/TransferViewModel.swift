import CopyEngineKit
import Foundation
import LibraryKit
import Observation

/// Backing model for the Transfer tab: the two live job lists, the transient
/// rate/ETA estimator, which job is selected for the detail pane, and the
/// engine actions (pause/resume/cancel/re-run) rows can invoke.
@MainActor
@Observable
final class TransferViewModel {
    let activeJobs = LiveQuery<[CopyJobRecord]>()
    let history = LiveQuery<[CopyJobRecord]>()
    let rateEstimator = TransferRateEstimator()

    var selectedJobId: String?

    /// Job ids with a pause/resume/cancel/re-run currently in flight — rows
    /// disable their action buttons for a job while it's a member of this set.
    private(set) var busyJobIds: Set<String> = []

    func start(model: AppModel) {
        guard let bundle = model.bundle, let queries = model.queries else { return }
        activeJobs.start(queries.observeActiveJobs(), in: bundle.dbPool) { model.presentError($0) }
        history.start(queries.observeJobHistory(limit: 50), in: bundle.dbPool) { model.presentError($0) }
    }

    func stop() {
        activeJobs.stop()
        history.stop()
    }

    /// Feeds every currently-active job's `bytesDone` to the rate estimator.
    /// Call whenever `activeJobs.value` changes.
    func observeProgress(_ jobs: [CopyJobRecord]) {
        for job in jobs {
            rateEstimator.observe(jobId: job.id, bytesDone: job.bytesDone)
        }
    }

    // MARK: Actions

    func pause(_ jobId: String, engine: CopyEngine) {
        runBusy(jobId) { await engine.pause(jobId: jobId) }
    }

    func resume(_ jobId: String, engine: CopyEngine, model: AppModel) {
        runBusy(jobId) {
            do { try await engine.resume(jobId: jobId) } catch { model.presentError(error) }
        }
    }

    func cancel(_ jobId: String, engine: CopyEngine) {
        runBusy(jobId) { await engine.cancel(jobId: jobId) }
    }

    /// Creates a new job with the same source/destinations/label (+ " (re-run)")
    /// targeting the same folder as `job`, and starts it.
    func rerun(_ job: CopyJobRecord, engine: CopyEngine, queries: LibraryQueries, model: AppModel) {
        runBusy(job.id) {
            do {
                let destinations = try queries.destinations(jobId: job.id).map { URL(fileURLWithPath: $0.rootPath) }
                var targetFolderId = LibraryBundle.rootFolderID
                if let assetId = job.assetId, let asset = try? queries.asset(id: assetId) {
                    targetFolderId = asset.folderId
                }
                let newJobId = try await engine.createJob(
                    source: URL(fileURLWithPath: job.sourcePath),
                    destinations: destinations,
                    label: job.label + " (re-run)",
                    targetFolderId: targetFolderId,
                    mode: job.mode
                )
                try await engine.start(jobId: newJobId)
                model.kickThumbnails()
                model.selectedTab = .transfer
                self.selectedJobId = newJobId
            } catch {
                model.presentError(error)
            }
        }
    }

    private func runBusy(_ jobId: String, _ operation: @escaping () async -> Void) {
        busyJobIds.insert(jobId)
        Task {
            await operation()
            busyJobIds.remove(jobId)
        }
    }
}
