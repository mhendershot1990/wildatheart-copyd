import Foundation
import GRDB

// MARK: - folder

/// An organizational bin in the library's folder tree.
public struct FolderRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "folder"

    public var id: String
    public var parentId: String?
    public var name: String
    public var sortOrder: Int

    public init(id: String, parentId: String?, name: String, sortOrder: Int = 0) {
        self.id = id
        self.parentId = parentId
        self.name = name
        self.sortOrder = sortOrder
    }
}

// MARK: - asset

/// A registered camera card volume or arbitrary folder, and everything copied from it.
public struct AssetRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "asset"

    public var id: String
    public var folderId: String
    public var name: String
    public var kind: AssetKind
    public var originVolumeName: String?
    public var originVolumeUUID: String?
    public var originPath: String
    public var registeredAt: Date
    public var registrationMode: RegistrationMode
    public var totalBytes: Int64
    public var fileCount: Int
    public var notes: String?
    /// The camera/card vendor `CardDetector` recognized at offload time, or
    /// `nil` for a plain folder / an unrecognized card layout. V2-M2 (`v3`
    /// migration, `ALTER ADD COLUMN`) — defaults `nil` so every pre-existing
    /// row (and every insert that doesn't pass it) is unaffected.
    public var cameraVendor: CameraVendor?
    /// The best-effort reel/roll name `CardDetector` derived (e.g. `"A001"`,
    /// `"C001R25P"`), or `nil` when not a recognized card or the reel
    /// couldn't be determined. V2-M2, same `v3` migration as `cameraVendor`.
    public var reelName: String?

    public init(
        id: String,
        folderId: String,
        name: String,
        kind: AssetKind,
        originVolumeName: String? = nil,
        originVolumeUUID: String? = nil,
        originPath: String,
        registeredAt: Date,
        registrationMode: RegistrationMode,
        totalBytes: Int64 = 0,
        fileCount: Int = 0,
        notes: String? = nil,
        cameraVendor: CameraVendor? = nil,
        reelName: String? = nil
    ) {
        self.id = id
        self.folderId = folderId
        self.name = name
        self.kind = kind
        self.originVolumeName = originVolumeName
        self.originVolumeUUID = originVolumeUUID
        self.originPath = originPath
        self.registeredAt = registeredAt
        self.registrationMode = registrationMode
        self.totalBytes = totalBytes
        self.fileCount = fileCount
        self.notes = notes
        self.cameraVendor = cameraVendor
        self.reelName = reelName
    }
}

// MARK: - file

/// A single file belonging to exactly one asset.
public struct FileRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "file"

    public var id: String
    public var assetId: String
    public var relativePath: String
    public var fileName: String
    public var ext: String
    public var sizeBytes: Int64
    public var modDate: Date?
    public var mediaKind: MediaKind
    /// The `clip` row this file is a member of (a sequence frame or RED
    /// `.R3D` part), or `nil` for a loose file. Set to `NULL` automatically
    /// if the clip is ever deleted (`ON DELETE SET NULL`).
    public var clipId: String?
    public var xxh64: String?
    public var hashedAt: Date?
    public var thumbState: ThumbState
    public var durationSec: Double?
    public var codec: String?
    public var resolution: String?
    public var timecode: String?

    public init(
        id: String,
        assetId: String,
        relativePath: String,
        fileName: String,
        ext: String,
        sizeBytes: Int64,
        modDate: Date? = nil,
        mediaKind: MediaKind,
        clipId: String? = nil,
        xxh64: String? = nil,
        hashedAt: Date? = nil,
        thumbState: ThumbState = .none,
        durationSec: Double? = nil,
        codec: String? = nil,
        resolution: String? = nil,
        timecode: String? = nil
    ) {
        self.id = id
        self.assetId = assetId
        self.relativePath = relativePath
        self.fileName = fileName
        self.ext = ext
        self.sizeBytes = sizeBytes
        self.modDate = modDate
        self.mediaKind = mediaKind
        self.clipId = clipId
        self.xxh64 = xxh64
        self.hashedAt = hashedAt
        self.thumbState = thumbState
        self.durationSec = durationSec
        self.codec = codec
        self.resolution = resolution
        self.timecode = timecode
    }
}

// MARK: - clip

/// A detected pro-format grouping of `file` rows under one asset: either an
/// image-sequence (ARRIRAW `.arx`/`.ari`, `.dng`, `.exr`, ...) or a RED
/// `.RDC` folder's `.R3D` parts. Produced by `ClipDetector` and written by
/// `CopyEngine.createJob` in the same transaction as the `file` rows it groups.
public struct ClipRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "clip"

    public var id: String
    public var assetId: String
    public var name: String
    public var clipType: ClipType
    /// Relative to the asset's root, same convention as `FileRecord.relativePath`.
    public var directoryPath: String
    public var ext: String
    public var frameCount: Int
    /// `nil` for a `.redClip` (its `.R3D` parts have no frame-number naming).
    public var firstFrame: Int?
    /// `nil` for a `.redClip` (its `.R3D` parts have no frame-number naming).
    public var lastFrame: Int?
    public var totalBytes: Int64

    public init(
        id: String,
        assetId: String,
        name: String,
        clipType: ClipType,
        directoryPath: String,
        ext: String,
        frameCount: Int,
        firstFrame: Int? = nil,
        lastFrame: Int? = nil,
        totalBytes: Int64
    ) {
        self.id = id
        self.assetId = assetId
        self.name = name
        self.clipType = clipType
        self.directoryPath = directoryPath
        self.ext = ext
        self.frameCount = frameCount
        self.firstFrame = firstFrame
        self.lastFrame = lastFrame
        self.totalBytes = totalBytes
    }
}

// MARK: - fileInstance

/// A copy of a file at one destination.
public struct FileInstanceRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "fileInstance"

    public var id: String
    public var fileId: String
    public var rootPath: String
    public var absolutePath: String
    /// Read back from the copy; `nil` if it never was (`.written`).
    public var xxh64: String?
    public var verifiedAt: Date?
    public var status: FileInstanceStatus
    /// V2-M3 (`v4` migration): JSON dictionary of every non-`xxh64` algorithm
    /// computed for this destination copy, algorithm raw value -> hex/id
    /// string. `nil` when the job only computed `xxh64` (the default).
    public var extraHashes: String?

    public init(
        id: String,
        fileId: String,
        rootPath: String,
        absolutePath: String,
        xxh64: String?,
        verifiedAt: Date? = nil,
        status: FileInstanceStatus,
        extraHashes: String? = nil
    ) {
        self.id = id
        self.fileId = fileId
        self.rootPath = rootPath
        self.absolutePath = absolutePath
        self.xxh64 = xxh64
        self.verifiedAt = verifiedAt
        self.status = status
        self.extraHashes = extraHashes
    }
}

// MARK: - fileHash

/// One additional (non-`xxh64`) algorithm's digest for a `file`, from V2-M3's
/// `HashKit`. `xxh64` itself stays on `file.xxh64` exactly as before — this
/// table only ever holds the extra algorithms a job's `hashAlgos` selected.
/// Composite primary key `(fileId, algo)`: at most one row per algorithm per
/// file, "last write wins" (`INSERT OR REPLACE`) if a file is ever re-hashed.
public struct FileHashRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "fileHash"

    public var fileId: String
    /// A `HashAlgorithm.rawValue` (`CopyEngineKit` owns that enum; `LibraryKit`
    /// stores it as a plain string to avoid a reverse dependency).
    public var algo: String
    public var value: String
    public var hashedAt: Date

    public init(fileId: String, algo: String, value: String, hashedAt: Date) {
        self.fileId = fileId
        self.algo = algo
        self.value = value
        self.hashedAt = hashedAt
    }
}

// MARK: - copyJob

/// A single offload/index job (a source scanned into zero or more destinations).
public struct CopyJobRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "copyJob"

    public var id: String
    public var createdAt: Date
    public var label: String
    public var state: JobState
    public var mode: JobMode
    public var sourcePath: String
    public var sourceVolumeUUID: String?
    public var assetId: String?
    public var bytesTotal: Int64
    public var bytesDone: Int64
    public var filesTotal: Int
    public var filesDone: Int
    public var startedAt: Date?
    public var finishedAt: Date?
    public var errorSummary: String?
    /// V2-M3 (`v4` migration): CSV of `HashAlgorithm.rawValue`s this job
    /// computes, e.g. `"xxh64,md5,c4"`. `CopyEngineKit` owns parsing/joining;
    /// `LibraryKit` just stores the string. Always includes `xxh64`.
    public var hashAlgos: String
    /// V2-M3 (`v4` migration): see `VerifyMode`.
    public var verifyMode: VerifyMode
    /// V2-M5 (`v5` migration): how many total attempts (the first pass plus
    /// automatic retries) a task within this job may take before it's left
    /// `.failed` for good. Default `1` — no automatic retries — matches
    /// every pre-M5 job's behavior exactly.
    public var maxRetries: Int
    /// V2-M5 (`v5` migration): how thoroughly this job preserves source file
    /// attributes at each destination after copying.
    public var preserveAttributes: AttributePreservation
    /// V2-M5 (`v5` migration): JSON-encoded `FileFilter` (`CopyEngineKit`
    /// owns the type; stored as opaque text here to avoid a reverse
    /// dependency, same convention as `hashAlgos`/`extraHashes`). `nil` when
    /// the job was created with no filter (every file scanned is included —
    /// v1 behavior).
    public var filterJSON: String?
    /// V2-M5 (`v5` migration): whether the source volume should be ejected
    /// once this job finishes. Not acted upon until V2-M7; stored now so the
    /// column exists ahead of that milestone.
    public var ejectSourceWhenDone: Bool
    /// wah-copyd (`v7` migration): `true` while `CopyEngine.createJob` is still
    /// inserting this job's rows in batches. Staging jobs are never queued,
    /// recovered or resumed; leftovers from a crash are deleted at startup.
    public var isStaging: Bool
    /// wah-copyd (`v11` migration): whether this job may replace files that
    /// already exist at a target path (safely: the old file is kept aside
    /// until the new copy verifies). `false` — the default, and what rows
    /// written by older helpers get — means such a file fails with
    /// `target_exists` and is left untouched.
    public var overwrite: Bool
    /// wah-copyd (`v12` migration): CSV of the lowercase, dot-less extensions
    /// that may form image sequences in this job (the server's editable
    /// `frame` list, passed by the client), so a re-run groups the same way.
    /// `nil` — what rows written by older helpers get, and jobs whose client
    /// sent no list — means `ClipDetector`'s default list; `""` means none.
    public var frameExtensions: String?

    public init(
        id: String,
        createdAt: Date,
        label: String,
        state: JobState,
        mode: JobMode,
        sourcePath: String,
        sourceVolumeUUID: String? = nil,
        assetId: String? = nil,
        bytesTotal: Int64 = 0,
        bytesDone: Int64 = 0,
        filesTotal: Int = 0,
        filesDone: Int = 0,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        errorSummary: String? = nil,
        hashAlgos: String = "xxh64",
        verifyMode: VerifyMode = .standard,
        maxRetries: Int = 1,
        preserveAttributes: AttributePreservation = .datesPerms,
        filterJSON: String? = nil,
        ejectSourceWhenDone: Bool = false,
        isStaging: Bool = false,
        overwrite: Bool = false,
        frameExtensions: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.label = label
        self.state = state
        self.mode = mode
        self.sourcePath = sourcePath
        self.sourceVolumeUUID = sourceVolumeUUID
        self.assetId = assetId
        self.bytesTotal = bytesTotal
        self.bytesDone = bytesDone
        self.filesTotal = filesTotal
        self.filesDone = filesDone
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.errorSummary = errorSummary
        self.hashAlgos = hashAlgos
        self.verifyMode = verifyMode
        self.maxRetries = maxRetries
        self.preserveAttributes = preserveAttributes
        self.filterJSON = filterJSON
        self.ejectSourceWhenDone = ejectSourceWhenDone
        self.isStaging = isStaging
        self.overwrite = overwrite
        self.frameExtensions = frameExtensions
    }
}

// MARK: - copyDestination

/// One destination root for a copy job.
public struct CopyDestinationRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "copyDestination"

    public var id: String
    public var jobId: String
    public var rootPath: String
    public var volumeUUID: String?
    /// V2-M5 (`v5` migration): this destination's settled outcome, written
    /// once its job finishes the run (`.completed`/`.failed`) — see
    /// `DestinationStatus`'s doc. `.pending` for the lifetime of the job
    /// otherwise (including while `.paused`/`.cancelled`/`.suspended`).
    public var status: DestinationStatus

    public init(id: String, jobId: String, rootPath: String, volumeUUID: String? = nil, status: DestinationStatus = .pending) {
        self.id = id
        self.jobId = jobId
        self.rootPath = rootPath
        self.volumeUUID = volumeUUID
        self.status = status
    }
}

// MARK: - copyTask

/// One per-file unit of work within a copy job; the resume checkpoint.
public struct CopyTaskRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "copyTask"

    public var id: String
    public var jobId: String
    public var fileId: String?
    public var sourcePath: String
    public var relativePath: String
    public var sizeBytes: Int64
    public var state: TaskState
    public var sourceXXH64: String?
    public var attempt: Int
    public var errorMessage: String?
    /// V2-M3 (`v4` migration): JSON dictionary of every non-`xxh64` algorithm
    /// this task's `hashAlgos` computed, algorithm raw value -> hex/id
    /// string. `nil` when the job only computed `xxh64` (the default).
    public var extraHashes: String?
    /// wah-copyd (`v8` migration): `FileFailureKind.rawValue` when the task
    /// failed for a classifiable reason (`source_changed`, …); `nil` otherwise.
    public var failureKind: String?
    /// wah-copyd (`v9` migration, copy plans): the target folder at the file's
    /// first destination (`copyTaskDestination` has every one). Job reports
    /// list and page by it. `nil` = the destination root itself.
    public var targetBase: String?
    /// wah-copyd (`v13` migration): the path under `targetBase` when the plan
    /// drops some of the source's folders. `nil` = `relativePath`.
    public var pathInTarget: String?

    /// `pathInTarget`, or `relativePath` if it is kept, of a `copyTask t`.
    public static let pathInTargetSQL = "COALESCE(t.pathInTarget, t.relativePath)"
    /// Path of a `copyTask t` under its first destination's root.
    public static let targetPathSQL = "COALESCE(t.targetBase || '/', '') || \(pathInTargetSQL)"

    public init(
        id: String,
        jobId: String,
        fileId: String? = nil,
        sourcePath: String,
        relativePath: String,
        sizeBytes: Int64,
        state: TaskState,
        sourceXXH64: String? = nil,
        attempt: Int = 0,
        errorMessage: String? = nil,
        extraHashes: String? = nil,
        failureKind: String? = nil,
        targetBase: String? = nil,
        pathInTarget: String? = nil
    ) {
        self.id = id
        self.jobId = jobId
        self.fileId = fileId
        self.sourcePath = sourcePath
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.state = state
        self.sourceXXH64 = sourceXXH64
        self.attempt = attempt
        self.errorMessage = errorMessage
        self.extraHashes = extraHashes
        self.failureKind = failureKind
        self.targetBase = targetBase
        self.pathInTarget = pathInTarget
    }
}

// MARK: - copyTaskCheckpoint

/// wah-copyd (`v8` migration): a resume point for a partially copied file —
/// every destination's `<file>.copying` holds at least `offset` bytes read
/// from a source with this identity. Deleted when the task finishes or the
/// job is cancelled.
public struct CopyTaskCheckpointRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "copyTaskCheckpoint"

    public var taskId: String
    public var offset: Int64
    public var sourceSize: Int64
    public var sourceMtimeNanos: Int64
    public var sourceInode: Int64
    public var sourceDevice: Int64
    public var updatedAt: Date

    public init(
        taskId: String, offset: Int64, sourceSize: Int64, sourceMtimeNanos: Int64,
        sourceInode: Int64, sourceDevice: Int64, updatedAt: Date
    ) {
        self.taskId = taskId
        self.offset = offset
        self.sourceSize = sourceSize
        self.sourceMtimeNanos = sourceMtimeNanos
        self.sourceInode = sourceInode
        self.sourceDevice = sourceDevice
        self.updatedAt = updatedAt
    }
}

// MARK: - preset

/// V2-M7: a named, reusable offload configuration — destinations, an
/// optional `{token}` label/subfolder template (`TemplateRenderer`, owned by
/// `CopyEngineKit`), which extra hash algorithms to compute, and the verify
/// mode. `NewOffloadSheet` applies one via its preset picker and can create
/// new ones via "Save as Preset…".
public struct PresetRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "preset"

    public var id: String
    public var name: String
    /// JSON array of destination root path strings (`CopyEngineKit`/`Offload`
    /// own the decode/encode; stored as opaque text here, same convention as
    /// `copyJob.filterJSON`/`hashAlgos`).
    public var destinationsJSON: String
    /// A `TemplateRenderer` template (e.g. `"{reel} {date}"`) rendered into
    /// the new job's label when this preset is applied. `""` (the default)
    /// renders to `""` — the sheet's own label default still applies.
    public var labelTemplate: String
    /// A `TemplateRenderer` template rendered into a relative path appended
    /// to every chosen destination root at job-creation time. `""` (the
    /// default) means "no subfolder — copy straight into the destination
    /// root", matching every job created before this milestone.
    public var subfolderTemplate: String
    /// CSV of `HashAlgorithm.rawValue`s, same convention/shape as
    /// `copyJob.hashAlgos` (always includes `xxh64`).
    public var hashAlgosCSV: String
    public var verifyMode: VerifyMode
    public var createdAt: Date

    public init(
        id: String,
        name: String,
        destinationsJSON: String,
        labelTemplate: String = "",
        subfolderTemplate: String = "",
        hashAlgosCSV: String = "xxh64",
        verifyMode: VerifyMode = .standard,
        createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.destinationsJSON = destinationsJSON
        self.labelTemplate = labelTemplate
        self.subfolderTemplate = subfolderTemplate
        self.hashAlgosCSV = hashAlgosCSV
        self.verifyMode = verifyMode
        self.createdAt = createdAt
    }
}

// MARK: - copyTaskDestination

/// Per-destination outcome of a single copy task. Composite primary key (taskId, destinationId).
public struct CopyTaskDestinationRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "copyTaskDestination"

    public var taskId: String
    public var destinationId: String
    public var state: TaskDestinationState
    public var destXXH64: String?
    /// wah-copyd (`v15` migration): the folder under this destination's root
    /// the file is written into. `nil` = the root itself.
    public var targetBase: String?
    /// wah-copyd (`v15` migration): the path under `targetBase` when the plan
    /// drops some of the source's folders. `nil` = the task's `relativePath`.
    public var pathInTarget: String?

    /// `pathInTarget`, or the kept path, of a `copyTaskDestination d` of a `copyTask t`.
    public static let pathInTargetSQL = "COALESCE(d.pathInTarget, t.relativePath)"
    /// Path of a `copyTaskDestination d` of a `copyTask t` under the destination's root.
    public static let targetPathSQL = "COALESCE(d.targetBase || '/', '') || \(pathInTargetSQL)"

    /// Path under this destination's root of a task's file.
    public func target(for relativePath: String) -> String {
        let path = pathInTarget ?? relativePath
        return targetBase.map { $0 + "/" + path } ?? path
    }

    public init(
        taskId: String, destinationId: String, state: TaskDestinationState, destXXH64: String? = nil,
        targetBase: String? = nil, pathInTarget: String? = nil
    ) {
        self.taskId = taskId
        self.destinationId = destinationId
        self.state = state
        self.destXXH64 = destXXH64
        self.targetBase = targetBase
        self.pathInTarget = pathInTarget
    }
}
