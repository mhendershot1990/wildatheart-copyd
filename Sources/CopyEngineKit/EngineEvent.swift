import Foundation
import LibraryKit

/// wah-copyd: push-style notifications from `CopyEngine`, delivered through
/// `CopyEngineConfig.eventSink`. The database stays the source of truth; these
/// exist so a headless host (the `wah-copyd` helper) can stream state changes
/// to its client without polling the database.
///
/// The sink is called synchronously from whichever thread produced the event
/// (the engine actor, or a background file-copy thread), so it must be cheap
/// and thread-safe — typically "serialize to a line and enqueue it".
public enum EngineEvent: Sendable {
    /// A job's persisted `state` changed. Emitted after the row is written.
    /// For `.completed`/`.failed`, emitted only after post-run work (MHL
    /// manifests) has finished, so "completed" implies manifests are on disk.
    case jobState(jobId: String, state: JobState, errorSummary: String?)

    /// Throttled byte/file progress for a running job (at most ~4/s per job,
    /// plus one on every completed file).
    case progress(jobId: String, bytesDone: Int64, filesDone: Int)

    /// One file (task) finished a copy/verify attempt — successfully or not.
    /// Not emitted for a file interrupted by pause/cancel (it will run again).
    case fileFinished(FileFinishedEvent)
}

public struct FileFinishedEvent: Sendable, Equatable {
    public struct Destination: Sendable, Equatable {
        public var destinationId: String
        public var rootPath: String
        public var verified: Bool
        public var errorMessage: String?
    }

    public var jobId: String
    public var taskId: String
    public var relativePath: String
    public var sizeBytes: Int64
    public var attempt: Int
    public var success: Bool
    /// Source hashes keyed by `HashAlgorithm.rawValue`.
    public var sourceHashes: [String: String]
    public var destinations: [Destination]
    public var errorMessage: String?
    /// wah-copyd (M3): `FileFailureKind.rawValue` for classifiable failures.
    public var failureKind: String? = nil
    /// wah-copyd (M3): bytes skipped by resuming from a checkpoint.
    public var resumedFromOffset: Int64 = 0
    /// wah-copyd (M3): non-fatal notes (e.g. a rejected resume checkpoint).
    public var notes: [String] = []
}
