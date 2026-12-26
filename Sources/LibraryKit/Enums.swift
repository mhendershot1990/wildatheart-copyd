import GRDB

// MARK: - String-raw-value enums backing CHECK'd columns.
//
// Each enum gets DatabaseValueConvertible "for free" via GRDB's extension on
// RawRepresentable types whose RawValue (String) is itself DatabaseValueConvertible.

/// The kind of asset registered into the library.
public enum AssetKind: String, Codable, Sendable, DatabaseValueConvertible {
    case cameraCard
    case folder
}

/// How an asset was brought into the library.
public enum RegistrationMode: String, Codable, Sendable, DatabaseValueConvertible {
    case offload
    case indexed
}

/// The broad media category of a file, derived from its UTType.
public enum MediaKind: String, Codable, Sendable, DatabaseValueConvertible {
    case video
    case image
    case audio
    case sidecar
    case other
}

/// Thumbnail generation state for a file.
public enum ThumbState: String, Codable, Sendable, DatabaseValueConvertible {
    case none
    case pending
    case done
    case unsupported
    case failed
}

/// Status of a copy of a file at a destination.
public enum FileInstanceStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case written
    case verified
    case failed
}

/// Lifecycle state of a copy job.
public enum JobState: String, Codable, Sendable, DatabaseValueConvertible {
    case scheduled
    case running
    case paused
    case suspended
    case cancelled
    case failed
    case completed
}

/// What kind of work a copy job performs.
///
/// `.verify` and `.mhlVerify` are V2-M3/M4 additions to the `v4` migration's
/// widened `copyJob.mode` CHECK — `.mhlVerify` (checking copied files against
/// an external ASC-MHL manifest) isn't implemented until V2-M4, but the CHECK
/// accepts it now so M4 needs no further schema rebuild.
public enum JobMode: String, Codable, Sendable, DatabaseValueConvertible {
    case offload
    case index
    /// Re-reads and re-hashes existing `fileInstance` copies of an asset's
    /// files, comparing against previously stored hashes. Writes nothing to
    /// media.
    case verify
    /// V2-M4: verify against an external ASC-MHL manifest. Not implemented
    /// until then; reserved here only so `v4`'s CHECK constraint never needs
    /// a second rebuild.
    case mhlVerify
}

/// How thoroughly a copy job verifies its work.
///
/// `.standard` (the default) verifies every destination against the
/// in-memory source hash computed during the copy pass. `.paranoid`
/// additionally re-reads the SOURCE file from disk after every destination
/// has verified, and re-hashes it, to catch the source itself having changed
/// or been misread between the original read and now. `.none` only compares
/// file sizes, so its copies end `.written`, never `.verified`.
public enum VerifyMode: String, Codable, Sendable, DatabaseValueConvertible {
    case none
    case standard
    case paranoid
}

/// State of a single per-file copy task within a job.
public enum TaskState: String, Codable, Sendable, DatabaseValueConvertible {
    case pending
    case copying
    case verifying
    case done
    case failed
}

/// Per-destination outcome of a copy task.
public enum TaskDestinationState: String, Codable, Sendable, DatabaseValueConvertible {
    case pending
    /// Copied with `VerifyMode.none`: the size matches, nothing was read back.
    case written
    case verified
    case failed
}

/// The kind of pro-format clip a `ClipDetector` grouping represents.
public enum ClipType: String, Codable, Sendable, DatabaseValueConvertible {
    case imageSequence
    case redClip
}

/// The camera/card vendor a `CardDetector` scan recognized, stored on
/// `AssetRecord.cameraVendor` (V2-M2).
public enum CameraVendor: String, Codable, Sendable, DatabaseValueConvertible {
    case red
    case arri
    case sony
    case blackmagic
    case dji
}

/// V2-M5: how thoroughly a copy job preserves source file attributes at each
/// destination after copying. `.none` copies bytes only; `.datesPerms` (the
/// default) also sets the destination's modification date + POSIX
/// permissions from the source; `.full` additionally copies extended
/// attributes (xattrs) via `copyfile`.
public enum AttributePreservation: String, Codable, Sendable, DatabaseValueConvertible {
    case none
    case datesPerms
    case full
}

/// V2-M5: the settled outcome of one `copyDestination` once its job has
/// finished the run (`.completed` or `.failed` — never written for a job
/// that landed on `.paused`/`.cancelled`/`.suspended`, whose destinations are
/// left `.pending` to be revisited on resume). `.completed` means every one
/// of that destination's `copyTaskDestination` rows is `.verified` or `.written`;
/// `.failed` means at least one is not.
public enum DestinationStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case pending
    case completed
    case failed
}
