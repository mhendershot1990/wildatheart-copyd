import CopyEngineKit
import Foundation
import LibraryKit

/// Engine events → client event lines + server spool.
///
/// | Engine event | stdout event | spooled for the server |
/// |---|---|---|
/// | `.progress` | `progress` | — (too chatty; the server's watchdog uses job events) |
/// | `.fileFinished` | `fileFinished` | `file.failed` when not successful |
/// | `.jobState` (running/paused/suspended/cancelled/scheduled) | `jobState` | `job.state` |
/// | `.jobState` (completed/failed) | `jobState`, then `jobCompleted` once the transfer log is written | `job.completed` (with `transferLogPath`) |
extension CopydServer {
    nonisolated func handleEngineEvent(_ event: EngineEvent) {
        switch event {
        case let .progress(jobId, bytesDone, filesDone):
            var line = refFields(jobId: jobId)
            line["event"] = "progress"
            line["jobId"] = jobId
            line["bytesDone"] = bytesDone
            line["filesDone"] = filesDone
            out.send(line)

        case let .fileFinished(file):
            var payload = refFields(jobId: file.jobId)
            payload["jobId"] = file.jobId
            payload["path"] = file.relativePath
            payload["size"] = file.sizeBytes
            payload["attempt"] = file.attempt
            payload["success"] = file.success
            payload["source"] = file.sourceHashes
            payload["destinations"] = file.destinations.map { d -> JSONObject in
                var object: JSONObject = ["id": d.destinationId, "rootPath": d.rootPath, "verified": d.verified]
                if let error = d.errorMessage { object["error"] = error }
                return object
            }
            if let error = file.errorMessage { payload["error"] = error }
            if let kind = file.failureKind { payload["failureKind"] = kind }
            if file.resumedFromOffset > 0 { payload["resumedFromOffset"] = file.resumedFromOffset }
            if !file.notes.isEmpty { payload["notes"] = file.notes }
            var line = payload
            line["event"] = "fileFinished"
            out.send(line)
            if !file.success {
                spoolEvent(type: "file.failed", payload: payload)
            }

        case let .jobState(jobId, state, errorSummary):
            var payload = refFields(jobId: jobId)
            payload["jobId"] = jobId
            payload["state"] = state.rawValue
            if let errorSummary { payload["errorSummary"] = errorSummary }
            var line = payload
            line["event"] = "jobState"
            out.send(line)
            switch state {
            case .completed, .failed:
                Task { await self.finalize(jobId: jobId, payload: payload) }
            case .scheduled, .running, .paused, .suspended, .cancelled:
                spoolEvent(type: "job.state", payload: payload)
            }
        }
    }

    /// Writes the transfer log for a settled job, then announces it.
    func finalize(jobId: String, payload: JSONObject) async {
        var completed = payload
        do {
            let url = try writeTransferLog(jobId: jobId)
            completed["transferLogPath"] = url.path
            completed["transferLogSchema"] = CopydVersion.transferLogSchema
        } catch {
            completed["transferLogError"] = String(describing: error)
        }
        if let detail = try? await jobDetail(jobId: jobId) {
            for key in ["bytesTotal", "bytesDone", "filesTotal", "filesDone", "destinations", "label", "mode"] {
                completed[key] = detail[key]
            }
        }
        var line = completed
        line["event"] = "jobCompleted"
        out.send(line)
        spoolEvent(type: "job.completed", payload: completed)
    }

    /// Spool write failures are surfaced on stdout: the launcher can't
    /// resend an event that never reached disk, so a human needs to know.
    nonisolated func spoolEvent(type: String, payload: JSONObject) {
        do {
            try spool.append(type: type, payload: payload)
        } catch {
            out.send([
                "event": "internalError",
                "message": "failed to spool \(type): \(error.localizedDescription)",
            ])
        }
    }
}
