import AppKit
import CopyEngineKit
import Foundation
import LibraryKit
import Observation

/// Watches for volumes unmounting/remounting while a library is open and
/// cooperatively suspends (then offers to resume) any job whose source or
/// destination lives on one. Owned by `AppModel` for the lifetime of the open
/// library — created in `AppModel.setBundle`, dropped (which removes its
/// `NSWorkspace` observers via `deinit`) in `AppModel.closeLibrary`.
///
/// Path-under-volume check: a simple `hasPrefix` on standardized paths (v1).
/// V2-M2: `CopyEngine.createJob` now populates `CopyJobRecord.sourceVolumeUUID`/
/// `CopyDestinationRecord.volumeUUID`, so `isJob` prefers comparing those against
/// the mounted/unmounted volume's own UUID (resolved from the mount/unmount
/// notification's `volumeURL`) whenever both sides have one — that survives a
/// volume remounting under a different path, which the path-prefix check alone
/// cannot. The path check remains as a fallback for jobs/destinations created
/// before this milestone (nil UUID columns) and for the case a volume's UUID
/// can't be resolved (e.g. it's already gone by the time `didUnmountNotification`
/// fires).
@MainActor
@Observable
final class VolumeMonitor {
    private let queries: LibraryQueries
    private let engine: CopyEngine

    // `nonisolated(unsafe)`: `deinit` is always `nonisolated`, even on a
    // `@MainActor` class, so these can't be plain main-actor-isolated stored
    // properties if `deinit` is going to remove the observers itself. Safe in
    // practice — nothing touches these off the main actor except that one
    // teardown path, and `NSObjectProtocol` tokens are opaque and inert.
    private nonisolated(unsafe) var unmountObserver: NSObjectProtocol?
    private nonisolated(unsafe) var mountObserver: NSObjectProtocol?

    /// Drives an informational "Volume X was removed — job suspended" alert.
    struct SuspendedNotice: Identifiable {
        let id = UUID()
        let jobLabel: String
        let volumeName: String
    }

    /// Drives the "Volume X reconnected. Resume job Y?" prompt.
    struct ReconnectPrompt: Identifiable {
        let id = UUID()
        let jobId: String
        let jobLabel: String
        let volumeName: String
    }

    var suspendedNotice: SuspendedNotice?
    var reconnectPrompt: ReconnectPrompt?

    init(queries: LibraryQueries, engine: CopyEngine) {
        self.queries = queries
        self.engine = engine

        let center = NSWorkspace.shared.notificationCenter
        unmountObserver = center.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] note in
            // `queue: .main` guarantees this runs on the main thread, but the
            // closure's own type isn't `@MainActor`-isolated, so hopping through
            // a `Task` is the simplest way to satisfy the isolation checker
            // when calling into this (`@MainActor`) instance's methods.
            Task { @MainActor in self?.handleUnmount(note) }
        }
        mountObserver = center.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleMount(note) }
        }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        if let unmountObserver { center.removeObserver(unmountObserver) }
        if let mountObserver { center.removeObserver(mountObserver) }
    }

    // MARK: - Unmount -> suspend

    private func handleUnmount(_ note: Notification) {
        guard let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        let volumePath = Self.standardized(volumeURL.path)
        let volumeUUID = Self.volumeUUID(for: volumeURL)
        guard let activeJobs = try? queries.activeJobs() else { return }

        for job in activeJobs where job.state == .running {
            guard isJob(job, under: volumePath, volumeUUID: volumeUUID) else { continue }
            let jobId = job.id
            let jobLabel = job.label
            let volumeName = volumeURL.lastPathComponent
            Task {
                await self.engine.suspendForVolumeLoss(jobId: jobId)
                self.suspendedNotice = SuspendedNotice(jobLabel: jobLabel, volumeName: volumeName)
            }
        }
    }

    // MARK: - Mount -> offer resume

    private func handleMount(_ note: Notification) {
        guard let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        let volumePath = Self.standardized(volumeURL.path)
        let volumeUUID = Self.volumeUUID(for: volumeURL)
        guard let activeJobs = try? queries.activeJobs() else { return }

        // One prompt at a time is sufficient for v1 — if several suspended jobs
        // match, the rest are still reachable (and resumable) from the Transfer
        // view's active-jobs list.
        guard let match = activeJobs.first(where: {
            $0.state == .suspended && isJob($0, under: volumePath, volumeUUID: volumeUUID)
        }) else {
            return
        }
        reconnectPrompt = ReconnectPrompt(jobId: match.id, jobLabel: match.label, volumeName: volumeURL.lastPathComponent)
    }

    func resumePromptedJob() {
        guard let prompt = reconnectPrompt else { return }
        reconnectPrompt = nil
        let jobId = prompt.jobId
        let engine = engine
        Task { try? await engine.resume(jobId: jobId) }
    }

    func dismissReconnectPrompt() {
        reconnectPrompt = nil
    }

    func dismissSuspendedNotice() {
        suspendedNotice = nil
    }

    // MARK: - Path / UUID helpers

    /// UUID-first: if `volumeUUID` is non-nil and the job's (or one of its
    /// destinations') own volume UUID column matches it, that's authoritative
    /// regardless of path. Otherwise falls back to the standardized-path-prefix
    /// check, same as v1.
    private func isJob(_ job: CopyJobRecord, under volumePath: String, volumeUUID: String?) -> Bool {
        if let volumeUUID, job.sourceVolumeUUID == volumeUUID { return true }
        if Self.isPath(job.sourcePath, under: volumePath) { return true }
        let destinations = (try? queries.destinations(jobId: job.id)) ?? []
        return destinations.contains { destination in
            if let volumeUUID, destination.volumeUUID == volumeUUID { return true }
            return Self.isPath(destination.rootPath, under: volumePath)
        }
    }

    /// Best-effort volume UUID for a just-(un)mounted volume's URL. `nil` if
    /// it can't be resolved — most notably, `didUnmountNotification` may fire
    /// after the volume is already inaccessible, in which case `isJob` simply
    /// falls back to the path check.
    private static func volumeUUID(for volumeURL: URL) -> String? {
        try? volumeURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func isPath(_ path: String, under volumePath: String) -> Bool {
        let standardizedPath = standardized(path)
        return standardizedPath == volumePath || standardizedPath.hasPrefix(volumePath + "/")
    }
}
