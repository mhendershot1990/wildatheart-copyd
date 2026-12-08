import AppKit
import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

/// Headless port of the retired GUI's `VolumeMonitor`:
/// - a volume unmounting under a running job → `suspendForVolumeLoss`
///   (in-flight files stop cleanly) + `volumeRemoved` event, spooled;
/// - a volume mounting again → every `.suspended` job whose source and
///   destinations are all reachable again is resumed automatically.
///
/// Card-insert offers are the launcher's job (it already watches volumes).
/// Notifications arrive on the main queue, which `wah-copyd`'s `main` keeps
/// alive with `RunLoop.main.run()`.
final class VolumeWatcher: @unchecked Sendable {
    private weak var server: CopydServer?
    private var observers: [NSObjectProtocol] = []

    init(server: CopydServer) {
        self.server = server
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) {
            [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            Task { await self?.server?.volumeUnmounted(path: url.standardizedFileURL.path) }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) {
            [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            Task { await self?.server?.volumeMounted(path: url.standardizedFileURL.path) }
        })
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
    }
}

extension CopydServer {
    /// Paths a job depends on: its source plus every destination root.
    func jobPaths(_ job: CopyJobRecord) async -> [String] {
        let destinations = (try? await bundle.dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == job.id).fetchAll(db)
        }) ?? []
        return [job.sourcePath] + destinations.map(\.rootPath)
    }

    static func isPath(_ path: String, under volumePath: String) -> Bool {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return standardized == volumePath || standardized.hasPrefix(volumePath.hasSuffix("/") ? volumePath : volumePath + "/")
    }

    public func volumeUnmounted(path volumePath: String) async {
        let running = (try? await bundle.dbPool.read { db in
            try CopyJobRecord.filter(Column("state") == JobState.running.rawValue).fetchAll(db)
        }) ?? []
        for job in running {
            let affected = await jobPaths(job).filter { Self.isPath($0, under: volumePath) }
            guard !affected.isEmpty else { continue }
            var payload = refFields(jobId: job.id)
            payload["jobId"] = job.id
            payload["volumePath"] = volumePath
            payload["role"] = affected.contains(job.sourcePath) ? "source" : "destination"
            var line = payload
            line["event"] = "volumeRemoved"
            out.send(line)
            spoolEvent(type: "volume.removed", payload: payload)
            await engine.suspendForVolumeLoss(jobId: job.id)
        }
    }

    public func volumeMounted(path volumePath: String) async {
        let suspended = (try? await bundle.dbPool.read { db in
            try CopyJobRecord.filter(Column("state") == JobState.suspended.rawValue).fetchAll(db)
        }) ?? []
        for job in suspended {
            let paths = await jobPaths(job)
            guard paths.contains(where: { Self.isPath($0, under: volumePath) }),
                  paths.allSatisfy({ FileManager.default.fileExists(atPath: $0) })
            else { continue }
            do {
                try await engine.resume(jobId: job.id)
                out.send(["event": "autoResumed", "jobId": job.id, "volumePath": volumePath])
            } catch {
                out.send(["event": "internalError", "message": "auto-resume \(job.id) failed: \(error)"])
            }
        }
    }
}
