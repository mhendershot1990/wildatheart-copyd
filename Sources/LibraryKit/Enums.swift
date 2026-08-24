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

/// Status of a verified copy of a file at a destination.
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

/// Whether a copy job writes to destinations (offload) or only indexes the source.
public enum JobMode: String, Codable, Sendable, DatabaseValueConvertible {
    case offload
    case index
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
