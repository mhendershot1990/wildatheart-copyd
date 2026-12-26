import Foundation
import GRDB
import LibraryKit
#if canImport(Darwin)
import Darwin
#endif

/// A per-job cooperative stop flag. Set by `CopyEngine.pause`/`cancel`, read from
/// `CopyPipeline` (via a job-specific `CopyEngineConfig.shouldStop` closure) on
/// whichever background thread is running that job's in-flight file copies —
/// hence the lock rather than plain actor isolation.
private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func set() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func isSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

/// Runs offload/index jobs: scans a source into a `LibraryBundle`'s database, then
/// copies (or, in `.index` mode, just hashes) every file, verifying every destination
/// byte-for-byte.
///
/// Actor-based and fully in-process for v1. `start` enqueues a job onto a serial,
/// in-creation-order queue driven by a detached `Task` the actor owns; only one job
/// runs at a time. `pause`/`cancel` are cooperative — they flip a per-job stop flag
/// that in-flight file tasks (running off-actor, per `CopyPipeline`) notice between
/// chunks and between files — and `recoverInterruptedJobs` cleans up after an
/// unclean process exit. Every transition here is written to the database before
/// the corresponding action completes (see each method's doc for the exact order).
public actor CopyEngine {
    private let bundle: LibraryBundle
    private let config: CopyEngineConfig

    /// Ids of jobs waiting for their turn on the queue, in the order `start`
    /// (or `resume`) was called. V2-M5: no longer strictly one-at-a-time — see
    /// `launchEligibleJobs` — but still the fairness backbone: a job earlier in
    /// this list is always considered for launch before any job after it.
    private var queue: [String] = []

    /// V2-M5: ids of every job `driveQueue` is currently driving through
    /// `runJob` — up to `config.maxConcurrentJobs` at once, provided their
    /// volume sets are pairwise disjoint. Was a single `runningJobId: String?`
    /// through M4; every use below is now a set-membership/count check instead.
    private var runningJobIds: Set<String> = []

    /// V2-M5: each currently-running job's volume set (source + every
    /// destination's volume identity — see `volumeSet(forJobId:)`), cached at
    /// launch time so `launchEligibleJobs` never needs to re-resolve an
    /// already-running job's volumes on every scan. Removed when that job
    /// finishes.
    private var runningVolumeSets: [String: Set<String>] = [:]

    /// `true` while a driver `Task` is actively draining `queue`/running jobs. Guards
    /// against starting a second driver when `start` is called while one is already
    /// running.
    private var isDriving = false

    /// Per-job stop flags, present only while that job is actually running.
    private var stopFlags: [String: StopFlag] = [:]

    /// Set by `pause`/`cancel` for a currently-running job, before the stop flag is
    /// set. `runJob`'s tail reads this once its task group drains to decide whether
    /// to land on `.paused`/`.cancelled` instead of `.completed`/`.failed`.
    private var pendingStopTarget: [String: JobState] = [:]

    /// wah-copyd: event-driven coordination replacing the old 5 ms polling
    /// loops. Every actor-state change that a waiter might care about (a job
    /// enqueued, a job finishing its run, a scheduled job stopped) bumps
    /// `changeGeneration` and resumes every parked waiter, which then re-checks
    /// its own condition. Because the check-then-park happens synchronously on
    /// the actor (no suspension in between), no wakeup can be lost.
    private var changeGeneration = 0
    private var changeWaiters: [CheckedContinuation<Void, Never>] = []

    private func notifyChange() {
        changeGeneration += 1
        let waiters = changeWaiters
        changeWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Returns as soon as `changeGeneration` differs from `generation` —
    /// immediately, if a change already happened since the caller sampled it.
    private func waitForChange(since generation: Int) async {
        guard changeGeneration == generation else { return }
        await withCheckedContinuation { changeWaiters.append($0) }
    }

    public init(bundle: LibraryBundle, config: CopyEngineConfig = CopyEngineConfig()) {
        self.bundle = bundle
        self.config = config
    }

    // MARK: - Job creation

    /// Scans `source` and, in one transaction, creates the asset/file rows plus the
    /// copyJob/copyDestination/copyTask/copyTaskDestination rows describing the work.
    /// Returns the new job's id. Does not start the job.
    ///
    /// - `mode: .offload` with N destinations creates N copyTaskDestination rows per
    ///   file, one per destination.
    /// - `mode: .index` is expected to be called with an empty `destinations` array:
    ///   the same rows are created, just with zero destinations, so each task is a
    ///   hash-only read of the source with no writes.
    /// - wah-copyd: `frameExtensions` (lowercase, no dot) are the extensions
    ///   that may form image sequences, stored with the job; `nil` uses
    ///   `ClipDetector.defaultFrameExtensions`.
    /// - wah-copyd: with a `plan`, every file is still registered, but only
    ///   planned files become tasks (`.copy` in offload jobs, `.inPlace` in
    ///   index jobs), each written under its decision's `targetFolder`.
    ///   `filesTotal`/`bytesTotal` then count tasks; the asset counts all files.
    public nonisolated func createJob(
        source: URL,
        destinations: [URL],
        label: String,
        targetFolderId: String,
        mode: JobMode,
        hashAlgos: [HashAlgorithm] = [.xxh64],
        verifyMode: VerifyMode = .standard,
        maxRetries: Int = 1,
        preserveAttributes: AttributePreservation = .datesPerms,
        filter: FileFilter? = nil,
        ejectSourceWhenDone: Bool = false,
        plan: CopyPlanSource? = nil,
        overwrite: Bool = false,
        frameExtensions: Set<String>? = nil
    ) throws -> String {
        // wah-copyd (M2): streamed, batched job creation. The old version
        // scanned the whole card into memory, then inserted every row in one
        // giant transaction on the engine actor — ~1 GB and 36 s of a blocked
        // actor (no pause/cancel/status) for a 250k-file card, while holding
        // the database write lock the whole time.
        //
        // Now: the job is inserted first as `isStaging` (invisible to the
        // queue, recovery and listings), files are walked one directory at a
        // time and inserted in batches of ~`insertBatchSize`, each in its own
        // short transaction, and the final transaction fills in the totals and
        // clears `isStaging`. Clip detection is per directory, which is exact:
        // RED clips and image sequences never span directories. `nonisolated`
        // so callers can run it off the actor; any failure deletes whatever
        // was inserted.
        let cardDetection = CardDetector.detect(root: source)
        let sourceVolumeIdentity = Self.volumeIdentity(for: source)
        let now = Date()
        let jobId = UUID().uuidString
        let assetId = UUID().uuidString
        let destinationRows = destinations.map { destination in
            CopyDestinationRecord(
                id: UUID().uuidString, jobId: jobId, rootPath: destination.path,
                volumeUUID: Self.volumeIdentity(for: destination).uuid
            )
        }
        let dbPool = bundle.dbPool

        try dbPool.write { db in
            try AssetRecord(
                id: assetId,
                folderId: targetFolderId,
                name: source.lastPathComponent,
                kind: cardDetection.isCameraCard ? .cameraCard : .folder,
                originVolumeName: sourceVolumeIdentity.name,
                originVolumeUUID: sourceVolumeIdentity.uuid,
                originPath: source.path,
                registeredAt: now,
                registrationMode: mode == .offload ? .offload : .indexed,
                totalBytes: 0,
                fileCount: 0,
                cameraVendor: cardDetection.vendor,
                reelName: cardDetection.reelName
            ).insert(db)
            try CopyJobRecord(
                id: jobId,
                createdAt: now,
                label: label,
                state: .scheduled,
                mode: mode,
                sourcePath: source.path,
                sourceVolumeUUID: sourceVolumeIdentity.uuid,
                assetId: assetId,
                hashAlgos: HashAlgoCSV.join(hashAlgos),
                verifyMode: verifyMode,
                maxRetries: maxRetries,
                preserveAttributes: preserveAttributes,
                filterJSON: FileFilterJSON.encode(filter),
                ejectSourceWhenDone: ejectSourceWhenDone,
                isStaging: true,
                overwrite: overwrite,
                frameExtensions: frameExtensions.map { $0.sorted().joined(separator: ",") }
            ).insert(db)
            for row in destinationRows { try row.insert(db) }
        }

        let context = InsertContext(
            assetId: assetId, jobId: jobId, sourceRootPath: source.path,
            destinationIds: destinationRows.map(\.id), mode: mode, plan: plan,
            frameExtensions: frameExtensions ?? ClipDetector.defaultFrameExtensions
        )
        var pendingDirectories: [[ScannedFile]] = []
        var pendingCount = 0
        var filesTotal = 0
        var bytesTotal: Int64 = 0
        var taskFiles = 0
        var taskBytes: Int64 = 0

        func flush() throws {
            guard !pendingDirectories.isEmpty else { return }
            let batch = pendingDirectories
            pendingDirectories = []
            pendingCount = 0
            try autoreleasepool {
                try dbPool.write { db in
                    for files in batch {
                        let added = try Self.insertDirectory(files, context: context, db: db)
                        taskFiles += added.files
                        taskBytes += added.bytes
                    }
                }
            }
        }

        do {
            try FileScanner.walk(root: source, filter: filter) { files in
                pendingDirectories.append(files)
                pendingCount += files.count
                filesTotal += files.count
                bytesTotal += files.reduce(Int64(0)) { $0 + $1.sizeBytes }
                if pendingCount >= Self.insertBatchSize { try flush() }
            }
            try flush()
            try dbPool.write { db in
                try db.execute(
                    sql: "UPDATE asset SET totalBytes = ?, fileCount = ? WHERE id = ?",
                    arguments: [bytesTotal, filesTotal, assetId]
                )
                try db.execute(
                    sql: "UPDATE copyJob SET bytesTotal = ?, filesTotal = ?, isStaging = 0 WHERE id = ?",
                    arguments: [taskBytes, taskFiles, jobId]
                )
            }
        } catch {
            try? Self.deleteJobAndAsset(jobId: jobId, assetId: assetId, db: dbPool)
            throw error
        }

        return jobId
    }

    /// Files per insert transaction while streaming a new job's rows.
    static let insertBatchSize = 2_000

    private struct InsertContext {
        let assetId: String
        let jobId: String
        let sourceRootPath: String
        let destinationIds: [String]
        let mode: JobMode
        let plan: CopyPlanSource?
        /// Extensions that may form image sequences (`ClipDetector.detect`).
        let frameExtensions: Set<String>

        /// Where this file's task writes; `nil` = no task for this file.
        func taskTarget(_ decision: PlanDecision?) -> PlanDecision? {
            guard plan != nil else { return PlanDecision(action: .copy) }
            guard let decision else { return nil }  // not in the plan → registered only
            switch (decision.action, mode) {
            case (.copy, .offload): return decision
            case (.inPlace, .index): return PlanDecision(action: .inPlace)
            default: return nil
            }
        }
    }

    /// Inserts one directory's clips, files, tasks and task-destination rows.
    /// Returns how many tasks (and bytes) it created.
    private static func insertDirectory(
        _ files: [ScannedFile], context: InsertContext, db: Database
    ) throws -> (files: Int, bytes: Int64) {
        let decisions = try context.plan?.decisions(for: files.map(\.relativePath)) ?? [:]
        var added = (files: 0, bytes: Int64(0))
        // V2-M1: clip rows go in BEFORE the file rows that reference them
        // (`file.clipId` is a foreign key). For image sequences, only the
        // middle frame is thumbnailed.
        var clipIdByRelativePath: [String: String] = [:]
        var imageSequenceMemberPaths: Set<String> = []
        var middleFrameRelativePaths: Set<String> = []
        for detected in ClipDetector.detect(files: files, frameExtensions: context.frameExtensions) {
            let clipId = UUID().uuidString
            try ClipRecord(
                id: clipId,
                assetId: context.assetId,
                name: detected.name,
                clipType: detected.clipType,
                directoryPath: detected.directoryPath,
                ext: detected.ext,
                frameCount: detected.frameCount,
                firstFrame: detected.firstFrame,
                lastFrame: detected.lastFrame,
                totalBytes: detected.totalBytes
            ).insert(db)
            for relativePath in detected.memberRelativePaths {
                clipIdByRelativePath[relativePath] = clipId
            }
            if detected.clipType == .imageSequence {
                imageSequenceMemberPaths.formUnion(detected.memberRelativePaths)
                let middleIndex = detected.frameCount / 2
                if detected.memberRelativePaths.indices.contains(middleIndex) {
                    middleFrameRelativePaths.insert(detected.memberRelativePaths[middleIndex])
                }
            }
        }

        let root = context.sourceRootPath.hasSuffix("/") ? String(context.sourceRootPath.dropLast()) : context.sourceRootPath
        for scannedFile in files {
            let fileId = UUID().uuidString
            try FileRecord(
                id: fileId,
                assetId: context.assetId,
                relativePath: scannedFile.relativePath,
                fileName: scannedFile.fileName,
                ext: scannedFile.ext,
                sizeBytes: scannedFile.sizeBytes,
                modDate: scannedFile.modDate,
                mediaKind: scannedFile.mediaKind,
                clipId: clipIdByRelativePath[scannedFile.relativePath],
                thumbState: initialThumbState(
                    for: scannedFile,
                    imageSequenceMemberPaths: imageSequenceMemberPaths,
                    middleFrameRelativePaths: middleFrameRelativePaths
                )
            ).insert(db)

            guard let target = context.taskTarget(decisions[scannedFile.relativePath]) else { continue }
            let taskId = UUID().uuidString
            try CopyTaskRecord(
                id: taskId,
                jobId: context.jobId,
                fileId: fileId,
                sourcePath: root + "/" + scannedFile.relativePath,
                relativePath: scannedFile.relativePath,
                sizeBytes: scannedFile.sizeBytes,
                state: .pending,
                targetBase: target.targetFolder,
                pathInTarget: target.pathInTarget
            ).insert(db)
            for destinationId in context.destinationIds {
                try CopyTaskDestinationRecord(taskId: taskId, destinationId: destinationId, state: .pending).insert(db)
            }
            added.files += 1
            added.bytes += scannedFile.sizeBytes
        }
        return added
    }

    /// Job first (cascades its tasks/destinations, which reference the
    /// asset's files), then the asset (cascades files/clips).
    private static func deleteJobAndAsset(jobId: String, assetId: String, db dbPool: DatabasePool) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM copyJob WHERE id = ?", arguments: [jobId])
            try db.execute(sql: "DELETE FROM asset WHERE id = ?", arguments: [assetId])
        }
    }

    /// wah-copyd: deletes jobs left `isStaging` by a crash during
    /// `createJob` (and their assets). Call at startup, before
    /// `recoverInterruptedJobs`/`requeueScheduledJobs`. Returns their ids.
    @discardableResult
    public func purgeStagingJobs() throws -> [String] {
        let staging = try bundle.dbPool.read { db in
            try CopyJobRecord.filter(Column("isStaging") == true).fetchAll(db)
        }
        for job in staging {
            try Self.deleteJobAndAsset(jobId: job.id, assetId: job.assetId ?? "", db: bundle.dbPool)
        }
        return staging.map(\.id)
    }

    /// V2-M3: creates a `.verify` job for an already-offloaded asset: re-reads
    /// and re-hashes every existing `fileInstance` copy of that asset's files,
    /// comparing against the hashes recorded when they were originally copied
    /// (`file.xxh64` / `fileHash` rows). Writes nothing to media — this only
    /// ever reads.
    ///
    /// Modeling note (simplest-correct choice, per the milestone spec): one
    /// `copyTask` per existing `fileInstance` (not per `file`) — `sourcePath`
    /// is the instance's `absolutePath`, so a file copied to three
    /// destinations gets three independent verify tasks, one per copy. There
    /// are no `copyDestination`/`copyTaskDestination` rows at all (mirrors
    /// `.index` mode's "zero destinations" shape) since a verify task's
    /// re-read target *is* the thing being checked, not something to fan out
    /// to. `hashAlgos` selects which algorithms to re-check; any algorithm
    /// that has no stored baseline (an asset never hashed with it) is simply
    /// skipped for that comparison rather than counted as a mismatch.
    public nonisolated func createVerifyJob(
        assetId: String,
        label: String,
        hashAlgos: [HashAlgorithm] = [.xxh64]
    ) throws -> String {
        let jobId = UUID().uuidString
        let now = Date()

        try bundle.dbPool.write { db in
            guard let asset = try AssetRecord.fetchOne(db, key: assetId) else {
                throw CopyEngineError.assetNotFound(assetId)
            }
            let files = try FileRecord.filter(Column("assetId") == assetId).fetchAll(db)
            let fileIds = files.map(\.id)
            let instances = fileIds.isEmpty
                ? []
                : try FileInstanceRecord.filter(fileIds.contains(Column("fileId"))).fetchAll(db)
            let sizeByFileId = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0.sizeBytes) })

            try CopyJobRecord(
                id: jobId,
                createdAt: now,
                label: label,
                state: .scheduled,
                mode: .verify,
                sourcePath: asset.originPath,
                assetId: assetId,
                bytesTotal: instances.reduce(Int64(0)) { $0 + (sizeByFileId[$1.fileId] ?? 0) },
                filesTotal: instances.count,
                hashAlgos: HashAlgoCSV.join(hashAlgos)
            ).insert(db)

            for instance in instances {
                try CopyTaskRecord(
                    id: UUID().uuidString,
                    jobId: jobId,
                    fileId: instance.fileId,
                    sourcePath: instance.absolutePath,
                    relativePath: instance.absolutePath,
                    sizeBytes: sizeByFileId[instance.fileId] ?? 0,
                    state: .pending
                ).insert(db)
            }
        }

        return jobId
    }

    /// V2-M4: creates a `.mhlVerify` job: verifies files on disk under some
    /// root against an *external* ASC-MHL/MHL-v1 manifest, rather than
    /// against this library's own recorded hashes (`.verify` mode's job).
    /// Writes nothing to media, and this asset-less job has no `assetId`.
    ///
    /// `manifestURL` may be:
    /// - an `ascmhl` folder itself, or a folder that CONTAINS one — either
    ///   way the LATEST generation (highest `NNNN`) is read as the
    ///   authoritative manifest (`MHLReader.readLatestGeneration`), and the
    ///   verify root is the folder the `ascmhl` folder lives in;
    /// - a single `.mhl` file (an ASC-MHL v2 generation, or a legacy v1
    ///   file) — the verify root is, per the v1 convention the milestone
    ///   calls for, that file's own parent directory (one level up from
    ///   `ascmhl/` first, if the file happens to live inside one).
    ///
    /// One `copyTask` per manifest entry (mirroring `.verify`'s "no
    /// destinations" shape): `sourcePath` is `root/relativePath`, and the
    /// manifest's expected hashes are stashed on the task itself
    /// (`sourceXXH64` for `.xxh64`, `extraHashes` for everything else) since
    /// there's no `file`/`fileHash` row to compare against for a manifest
    /// that didn't come from this library.
    ///
    /// Extras detection (simplest correct implementation, per the milestone):
    /// `FileScanner.scan(root:)` — which already always skips any `ascmhl`
    /// directory by name — is run over the verify root, and every scanned
    /// relative path absent from the manifest is recorded up front in
    /// `errorSummary` as an informational note. This is a one-time,
    /// creation-time snapshot: it does not re-scan for extras added after
    /// the job is created, and (per the milestone) a job with only-extras
    /// (every manifest entry itself verifies) still completes — `runJob`'s
    /// existing completion path already leaves a successful job's
    /// `errorSummary` untouched, so this note survives to `.completed`.
    public nonisolated func createMHLVerifyJob(manifestURL: URL, label: String) throws -> String {
        let (root, manifest) = try Self.resolveMHLManifest(at: manifestURL)
        let jobId = UUID().uuidString
        let now = Date()

        let manifestPaths = Set(manifest.entries.map(\.relativePath))
        let extrasNote: String?
        do {
            let scanned = try FileScanner.scan(root: root)
            extrasNote = Self.extrasSummary(scanned.map(\.relativePath).filter { !manifestPaths.contains($0) }.sorted())
        } catch {
            extrasNote = "Couldn't check for files not in the manifest. \(error)"
        }
        let algosUsed = Set(manifest.entries.flatMap { Array($0.hashes.keys) })

        try bundle.dbPool.write { db in
            try CopyJobRecord(
                id: jobId,
                createdAt: now,
                label: label,
                state: .scheduled,
                mode: .mhlVerify,
                sourcePath: root.path,
                assetId: nil,
                bytesTotal: manifest.entries.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) },
                filesTotal: manifest.entries.count,
                errorSummary: extrasNote,
                hashAlgos: HashAlgoCSV.join(Array(algosUsed))
            ).insert(db)

            for entry in manifest.entries {
                try CopyTaskRecord(
                    id: UUID().uuidString,
                    jobId: jobId,
                    fileId: nil,
                    sourcePath: root.appendingPathComponent(entry.relativePath).path,
                    relativePath: entry.relativePath,
                    sizeBytes: entry.sizeBytes ?? 0,
                    state: .pending,
                    sourceXXH64: entry.hashes[.xxh64],
                    extraHashes: ExtraHashesJSON.encode(entry.hashes)
                ).insert(db)
            }
        }

        return jobId
    }

    /// `nil` when there are no extras (the common case) — matches
    /// `errorSummary`'s existing "only set when there's something to say"
    /// convention elsewhere in this file.
    private static func extrasSummary(_ extraPaths: [String]) -> String? {
        guard !extraPaths.isEmpty else { return nil }
        let shown = extraPaths.prefix(5).joined(separator: ", ")
        let more = extraPaths.count > 5 ? ", …" : ""
        return "\(extraPaths.count) file\(extraPaths.count == 1 ? "" : "s") on disk not in manifest: \(shown)\(more)"
    }

    /// Resolves `manifestURL` (a `.mhl` file, an `ascmhl` folder, or a folder
    /// containing one) to `(verify root, parsed manifest)`. See
    /// `createMHLVerifyJob`'s doc for the exact rules.
    private static func resolveMHLManifest(at manifestURL: URL) throws -> (root: URL, manifest: MHLReadResult) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: manifestURL.path, isDirectory: &isDirectory) else {
            throw CopyEngineError.manifestNotFound(manifestURL.path)
        }

        if isDirectory.boolValue {
            let isAscmhlFolderItself = manifestURL.lastPathComponent == "ascmhl"
            let ascmhlDir = isAscmhlFolderItself ? manifestURL : manifestURL.appendingPathComponent("ascmhl", isDirectory: true)
            let root = isAscmhlFolderItself ? manifestURL.deletingLastPathComponent() : manifestURL
            guard fm.fileExists(atPath: ascmhlDir.path) else {
                throw CopyEngineError.manifestNotFound(manifestURL.path)
            }
            let manifest = try MHLReader.readLatestGeneration(ascmhlFolder: ascmhlDir)
            return (root, manifest)
        }

        let manifest = try MHLReader.read(fileAt: manifestURL)
        let parent = manifestURL.deletingLastPathComponent()
        let root = parent.lastPathComponent == "ascmhl" ? parent.deletingLastPathComponent() : parent
        return (root, manifest)
    }

    /// V2-M2: best-effort volume identity for `url` — these `asset`/`copyJob`/
    /// `copyDestination` columns existed since v1 but were never populated.
    /// Nil-tolerant by design: `URLResourceValues` for a plain folder still
    /// resolves to *some* volume (whichever one it happens to sit on, most
    /// often the boot volume) rather than throwing, so this simply reports
    /// whatever it finds — a plain folder's origin volume UUID being "just the
    /// boot volume's" is expected, not an error case. `.volumeURLKey` is
    /// fetched alongside `.volumeNameKey`/`.volumeUUIDStringKey` per the
    /// milestone's note (it's how a caller could tell whether `url` itself
    /// sits at a volume's own root), but isn't persisted anywhere — there's
    /// no dedicated column for it, and every real offload source/destination
    /// is either a mounted volume's root or a folder living on one, so the
    /// name/UUID pair alone is what the schema asks for. Returns `(nil, nil)`
    /// only if resolving resource values fails outright (e.g. `url` no
    /// longer exists).
    private static func volumeIdentity(for url: URL) -> (name: String?, uuid: String?) {
        guard let values = try? url.resourceValues(
            forKeys: [.volumeNameKey, .volumeUUIDStringKey, .volumeURLKey]
        ) else {
            return (nil, nil)
        }
        return (values.volumeName, values.volumeUUIDString)
    }

    /// Milestone 8: `ThumbnailKit` only ever processes rows left `pending` here —
    /// video/image files get a thumbnail attempt, everything else (audio, sidecar,
    /// other) is `unsupported` from the start so it's never even considered.
    ///
    /// Tradeoff, noted per the milestone: thumbnails are generated from the SOURCE
    /// (`asset.originPath`), not a destination copy, even for `.offload` jobs — the
    /// source is still mounted at job-creation time, and this keeps `ThumbnailKit`
    /// decoupled from any particular job's destination set (an index job has none).
    /// If the source card is ejected before `ThumbnailService` reaches a given
    /// `pending` row, that row ends up `failed` — which is retryable (reset it back
    /// to `pending`) but v1 has no automatic retry loop for it.
    private static func initialThumbStateByMediaKind(for mediaKind: MediaKind) -> ThumbState {
        switch mediaKind {
        case .video, .image: return .pending
        case .audio, .sidecar, .other: return .unsupported
        }
    }

    /// V2-M1: same per-`mediaKind` rule as above, except for a file that
    /// belongs to an `.imageSequence` clip — there, only the single "middle
    /// frame" (index `frameCount / 2` in ascending-frame order, computed by
    /// the caller) gets `pending`; every other member of that sequence is
    /// `unsupported` from the start, so a 56k-frame ARRIRAW day folder never
    /// even attempts 56k thumbnails. A `.redClip` (RED `.R3D` parts) is not
    /// in `imageSequenceMemberPaths` at all, so it falls straight through to
    /// the ordinary per-`mediaKind` rule and gets thumbnailed like any other
    /// video file. A loose file (in neither set) is unaffected.
    private static func initialThumbState(
        for scannedFile: ScannedFile,
        imageSequenceMemberPaths: Set<String>,
        middleFrameRelativePaths: Set<String>
    ) -> ThumbState {
        if imageSequenceMemberPaths.contains(scannedFile.relativePath) {
            return middleFrameRelativePaths.contains(scannedFile.relativePath) ? .pending : .unsupported
        }
        return initialThumbStateByMediaKind(for: scannedFile.mediaKind)
    }

    // MARK: - Queue / parallel scheduling

    /// Enqueues `jobId` to run and returns immediately — it does not wait for the
    /// job to reach any particular state. Jobs are considered strictly in the order
    /// `start`/`resume` was called for them (see `launchEligibleJobs`), and this one
    /// runs as soon as it's eligible — immediately, if the queue was empty and
    /// nothing currently running conflicts with it. Throws `.jobNotFound` if no such
    /// job exists; otherwise never waits on the job itself, only on the (fast)
    /// existence check.
    public func start(jobId: String) async throws {
        let exists = try await bundle.dbPool.read { db in
            try CopyJobRecord.filter(Column("id") == jobId).fetchCount(db) > 0
        }
        guard exists else { throw CopyEngineError.jobNotFound(jobId) }
        queue.append(jobId)
        kickDriver()
    }

    /// Starts the background driver `Task` if one isn't already draining the queue.
    private func kickDriver() {
        notifyChange()
        guard !isDriving else { return }
        isDriving = true
        Task { await self.driveQueue() }
    }

    /// V2-M5: drives the queue until both it and `runningJobIds` are empty,
    /// launching every eligible job it can on each pass (see
    /// `launchEligibleJobs`) and briefly polling between passes otherwise — the
    /// same lightweight poll-based coordination `awaitJob`/`waitUntilIdle`
    /// already use elsewhere in this actor, rather than a continuation registry
    /// that would need to fire on every job's every possible exit path AND on
    /// every new `start`/`resume` call.
    private func driveQueue() async {
        while true {
            let generation = changeGeneration
            let launchedAny = await launchEligibleJobs()
            if queue.isEmpty, runningJobIds.isEmpty {
                break
            }
            if !launchedAny {
                await waitForChange(since: generation)
            }
        }
        isDriving = false
        notifyChange()
    }

    /// Scans `queue` front-to-back once, launching (removing from `queue`, adding
    /// to `runningJobIds`, and spawning its `runJob`) every job whose volume set is
    /// disjoint from every already-running job's — including any launched earlier
    /// in this very scan — until either the queue is exhausted or
    /// `config.maxConcurrentJobs` jobs are running. Returns whether anything was
    /// launched.
    ///
    /// Fairness note (deliberate, per the milestone): a job that conflicts with
    /// something already running is left in place in `queue`, at its original
    /// position — it is never skipped past permanently. But a LATER, non-conflicting
    /// job in the queue may still launch ahead of it on this same scan: queue order
    /// is "first eligible wins its turn", not "no job may start before an earlier
    /// one has".
    private func launchEligibleJobs() async -> Bool {
        var launchedAny = false
        var index = 0
        while index < queue.count {
            guard runningJobIds.count < max(1, config.maxConcurrentJobs) else { break }
            let jobId = queue[index]
            let candidateVolumes = await volumeSet(forJobId: jobId)

            // `await` above yields the actor — e.g. a concurrent `pause`/`cancel` on
            // a still-`.scheduled` job removes it from `queue` directly (see
            // `requestStop`'s `.wasScheduled` branch). Re-validate that `jobId` is
            // still sitting at `index` before touching the array; if the queue
            // shifted out from under this scan, just retry this same index next
            // iteration rather than risk removing/launching the wrong job.
            guard index < queue.count, queue[index] == jobId else { continue }

            let conflicts = runningVolumeSets.values.contains { !$0.isDisjoint(with: candidateVolumes) }
            guard !conflicts else {
                index += 1
                continue
            }

            queue.remove(at: index)
            runningJobIds.insert(jobId)
            runningVolumeSets[jobId] = candidateVolumes
            launchedAny = true
            Task {
                await self.runJob(jobId: jobId)
                await self.finishRunning(jobId: jobId)
            }
            // Item at `index` was removed, so the next candidate has shifted down
            // to `index` already — don't advance.
        }
        return launchedAny
    }

    /// Called once `runJob` has fully returned for `jobId` (its final DB write
    /// included) — releases it from `runningJobIds`/`runningVolumeSets` so
    /// `launchEligibleJobs` can consider whatever's next in `queue` against a
    /// volume set that no longer includes this job's.
    private func finishRunning(jobId: String) {
        runningJobIds.remove(jobId)
        runningVolumeSets[jobId] = nil
        notifyChange()
    }

    /// V2-M5: `jobId`'s volume set — its source's volume identity plus every one
    /// of its destinations' — used to decide whether it may run concurrently with
    /// whatever else is currently running. Reads the already-persisted
    /// `sourceVolumeUUID`/`volumeUUID` columns (resolved once, at `createJob` time)
    /// rather than re-resolving `URLResourceValues` live. `[]` if the job no longer
    /// exists (defensive; shouldn't happen for anything still in `queue`).
    private func volumeSet(forJobId jobId: String) async -> Set<String> {
        let dbPool = bundle.dbPool
        let fetched = try? await dbPool.read { db -> (CopyJobRecord, [CopyDestinationRecord])? in
            guard let job = try CopyJobRecord.fetchOne(db, key: jobId) else { return nil }
            let destinations = try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
            return (job, destinations)
        }
        guard let (job, destinations) = fetched ?? nil else { return [] }

        // V2-M8: when `allowSharedSourceParallelJobs` is set, the job's SOURCE
        // volume is left out of its set entirely — only destinations still have
        // to be disjoint against every other running job's. This is the whole
        // mechanism: `launchEligibleJobs` already just does a plain
        // `isDisjoint(with:)` check against this set, so omitting the source key
        // here is sufficient to let two jobs sharing a source volume run at once
        // (their destinations still must not overlap).
        var result: Set<String> = []
        if !config.allowSharedSourceParallelJobs {
            result.insert(volumeKey(uuid: job.sourceVolumeUUID, path: job.sourcePath))
        }
        for destination in destinations {
            result.insert(volumeKey(uuid: destination.volumeUUID, path: destination.rootPath))
        }
        return result
    }

    /// A root's volume-identity key for disjointness comparisons: the test-only
    /// `config.volumeIdentityOverride` if one is set (always wins — real fixtures
    /// under a single boot volume would otherwise never look disjoint, defeating
    /// any parallelism test), else the real, already-persisted volume UUID if one
    /// resolved at job-creation time, else the root path itself as a last resort
    /// (two jobs sharing a volume with no resolvable UUID are still correctly
    /// treated as conflicting, since they'd share the same path-derived key only if
    /// the path is literally the same root).
    private func volumeKey(uuid: String?, path: String) -> String {
        if let override = config.volumeIdentityOverride {
            return override(path)
        }
        if let uuid {
            return "uuid:\(uuid)"
        }
        return "path:\(path)"
    }

    // MARK: - V2-M7: queue priority

    /// Moves `jobId` one position up or down within the SCHEDULED queue
    /// array only — a job that's currently running (or terminal, or not in
    /// the queue at all) is untouched. A no-op if `jobId` isn't currently
    /// waiting in `queue`, or if the move would go past either end.
    public func moveScheduledJob(jobId: String, direction: MoveDirection) async {
        guard let index = queue.firstIndex(of: jobId) else { return }
        switch direction {
        case .up:
            guard index > 0 else { return }
            queue.swapAt(index, index - 1)
        case .down:
            guard index < queue.count - 1 else { return }
            queue.swapAt(index, index + 1)
        }
    }

    // MARK: - Pause / resume / cancel

    /// Cooperative pause: sets the job's stop flag so its in-flight file task(s) stop
    /// between chunks, delete their partial output, and reset to `pending` (their
    /// `copyTaskDestination` rows go back to `pending` too); already-`done` tasks are
    /// untouched. Waits for that cleanup to finish before returning. A merely
    /// `.scheduled` job (never started) is paused immediately with nothing to wait
    /// for. No-op if the job doesn't exist or is already in a terminal state.
    public func pause(jobId: String) async {
        await requestStop(jobId: jobId, target: .paused)
    }

    /// Same cooperative stop + partial-output cleanup as `pause`, landing on the
    /// terminal `.cancelled` state instead (history is kept; the job never runs
    /// again). A `.scheduled` job can be cancelled before it ever runs.
    public func cancel(jobId: String) async {
        await requestStop(jobId: jobId, target: .cancelled)
    }

    /// Milestone 8: the same cooperative stop + partial-output cleanup as `pause`,
    /// but for a volume (source or destination) that just disappeared out from under
    /// a running job — `VolumeMonitor` calls this on unmount — rather than a
    /// user-initiated pause. Lands on `.suspended` instead of `.paused`; `resume`
    /// accepts either. Reuses `requestStop` as-is: `.suspended` is already both the
    /// transitional state `requestStop` writes for any running-job stop *and* a valid
    /// `target`, so this needs no changes there — it's `pause`/`cancel`'s sibling with
    /// a different terminal label, not a new code path.
    public func suspendForVolumeLoss(jobId: String) async {
        await requestStop(jobId: jobId, target: .suspended)
    }

    /// Shared pause/cancel implementation.
    ///
    /// DB-first ordering: this first writes the *intent* — `.paused`/`.cancelled`
    /// directly if the job was merely `.scheduled` (nothing in flight to wait for),
    /// or the transitional `.suspended` state if it was `.running` (recording "a stop
    /// is in progress" before the flag that causes it is even set) — then sets the
    /// stop flag and waits. The *final* `.paused`/`.cancelled` row is written by
    /// `runJob`'s tail only once every in-flight task has actually stopped and reset
    /// itself, per the milestone's "final row write happens after cleanup" rule.
    private func requestStop(jobId: String, target: JobState) async {
        let dbPool = bundle.dbPool
        enum Branch { case wasScheduled, wasRunning, alreadyStopping, wasPausedNowCancelled, terminal, missing }

        let branch: Branch = (try? await dbPool.write { db -> Branch in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return .missing }
            switch job.state {
            case .scheduled:
                job.state = target
                try job.update(db)
                return .wasScheduled
            case .running:
                job.state = .suspended
                try job.update(db)
                return .wasRunning
            case .suspended:
                return .alreadyStopping
            case .paused where target == .cancelled:
                // wah-copyd (M3): a paused job may hold resume partials, so
                // cancelling it is meaningful: it ends the job and cleans up.
                job.state = .cancelled
                job.finishedAt = Date()
                try job.update(db)
                return .wasPausedNowCancelled
            case .paused, .cancelled, .failed, .completed:
                return .terminal
            }
        }) ?? .missing

        switch branch {
        case .wasScheduled:
            queue.removeAll { $0 == jobId }
            config.eventSink?(.jobState(jobId: jobId, state: target, errorSummary: nil))
            notifyChange()

        case .wasRunning, .alreadyStopping:
            // Last-writer-wins if pause and cancel race: whichever call observes
            // `.running`/`.suspended` last decides the eventual terminal state.
            pendingStopTarget[jobId] = target
            let flag = stopFlags[jobId] ?? StopFlag()
            stopFlags[jobId] = flag
            flag.set()
            await waitUntilNoLongerActive(jobId: jobId)

        case .wasPausedNowCancelled:
            Self.discardPartials(jobId: jobId, dbPool: dbPool)
            config.eventSink?(.jobState(jobId: jobId, state: .cancelled, errorSummary: nil))
            notifyChange()

        case .terminal, .missing:
            break
        }
    }

    /// Waits until `jobId` is no longer the job `driveQueue` is actively driving —
    /// i.e. until `runJob` has fully returned, final DB write and all. Simplest-
    /// correct choice for M4: a short poll, rather than a continuation registry that
    /// would need to cover every exit path (`paused`/`cancelled`/`completed`/`failed`).
    ///
    /// M4 originally polled the job's own DB `state` instead of `runningJobId`
    /// (looping while it read `.running`/`.suspended`). Milestone 8's
    /// `suspendForVolumeLoss` breaks that: its target *and* the transitional value
    /// `requestStop` writes while a stop is in flight are both `.suspended`, so
    /// polling raw state could never tell "still stopping" apart from "settled,
    /// waiting to be resumed" and would spin forever. `runningJobId` has no such
    /// ambiguity — `driveQueue` clears it only once `runJob` (including its final
    /// write) has completely finished, whatever state it landed on — so this now
    /// polls that instead, which is simpler besides (no DB round-trip per poll).
    ///
    /// V2-M5: `runningJobId` became `runningJobIds: Set<String>` (multiple jobs may
    /// now run at once) — this is simply a membership check instead of an equality
    /// check, same polling otherwise; `finishRunning` removes `jobId` from the set
    /// only once its `runJob` call has fully returned, so the "no such ambiguity"
    /// reasoning above still holds per-job.
    private func waitUntilNoLongerActive(jobId: String) async {
        while runningJobIds.contains(jobId) {
            await waitForChange(since: changeGeneration)
        }
    }

    /// Re-enqueues a `.paused` job: `pending` tasks are re-run as-is; `failed` tasks
    /// are reset to `pending` with `attempt` incremented and `errorMessage` cleared
    /// (and their `copyTaskDestination` rows reset to `pending`); `done` tasks are
    /// skipped. Writes the job to `.scheduled` and hands it to the same serial queue
    /// `start` uses — `runJob` itself flips it to `.running` once it's actually next.
    /// Also accepts a `.suspended` job (Milestone 8's `suspendForVolumeLoss`, or one
    /// left `.suspended` by `recoverInterruptedJobs` after a crash) — from here on out
    /// `.suspended` is handled identically to `.paused`, since both describe a job
    /// with a clean, already-reset set of pending tasks waiting to be re-queued; only
    /// how it *got* there differs. Throws `.jobNotFound` / `.jobNotPaused` without
    /// changing anything if the job doesn't exist or isn't currently paused/suspended.
    public func resume(jobId: String) async throws {
        try await bundle.dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else {
                throw CopyEngineError.jobNotFound(jobId)
            }
            guard job.state == .paused || job.state == .suspended else {
                throw CopyEngineError.jobNotPaused(jobId)
            }

            let failedTasks = try CopyTaskRecord
                .filter(Column("jobId") == jobId)
                .filter(Column("state") == TaskState.failed.rawValue)
                .fetchAll(db)
            for task in failedTasks {
                _ = try Self.resetFailedTaskForRetry(task, in: db)
            }

            job.state = .scheduled
            job.finishedAt = nil
            try job.update(db)
        }

        queue.append(jobId)
        config.eventSink?(.jobState(jobId: jobId, state: .scheduled, errorSummary: nil))
        kickDriver()
    }

    /// wah-copyd: like `resume`, but also accepts a `.failed` job — the
    /// launcher's "Retry" action on a finished-with-failures offload. Failed
    /// tasks are reset (attempt + 1) and re-run; `done` tasks are skipped, so
    /// only the files that didn't verify are copied again.
    public func retry(jobId: String) async throws {
        try await bundle.dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else {
                throw CopyEngineError.jobNotFound(jobId)
            }
            guard job.state == .failed else { return }
            job.state = .paused
            job.errorSummary = nil
            try job.update(db)
        }
        try await resume(jobId: jobId)
    }

    /// wah-copyd: the scheduled queue lives in memory, so a job that was
    /// `.scheduled` (queued, never started) when the process exited would
    /// otherwise sit in the database forever. Re-enqueues every such job in
    /// creation order. Call once at startup, after `recoverInterruptedJobs`.
    @discardableResult
    public func requeueScheduledJobs() async throws -> [String] {
        let ids = try await bundle.dbPool.read { db in
            try CopyJobRecord
                .filter(Column("state") == JobState.scheduled.rawValue)
                .filter(Column("isStaging") == false)
                .order(Column("createdAt"))
                .fetchAll(db)
                .map(\.id)
        }
        let fresh = ids.filter { !queue.contains($0) && !runningJobIds.contains($0) }
        guard !fresh.isEmpty else { return [] }
        queue.append(contentsOf: fresh)
        kickDriver()
        return fresh
    }

    // MARK: - Crash recovery

    /// Finds jobs left in `.running` OR `.suspended` by an unclean shutdown — either
    /// a job the process was actively driving, or one whose `pause`/`cancel` was
    /// still mid-flight (the transitional state written before the stop flag, per
    /// `requestStop`) when the process exited, so it never reached its final
    /// `.paused`/`.cancelled` row. `.suspended` also covers a future auto-suspend
    /// (e.g. Milestone 8's volume-unmount handling) left mid-flight across app
    /// restarts, for the same reason. Resets their `copying`/`verifying` tasks — and
    /// those tasks' `copyTaskDestination` rows — to `pending`, deletes every stray
    /// `*.copying` file under each of the job's destination roots, and sets each job
    /// to `.paused`. Returns the affected job ids so the UI can offer to resume them.
    ///
    /// Deliberately synchronous (`throws`, not `async throws`) and not called
    /// automatically: `CopyEngine.init` is non-throwing, so wiring this in there would
    /// mean silently swallowing a failure to recover. Simplest choice for M4 is to
    /// make this an explicit call the app makes right after opening a library / before
    /// creating a `CopyEngine` for it — noted here since the milestone left the choice
    /// open.
    public func recoverInterruptedJobs() throws -> [String] {
        let dbPool = bundle.dbPool
        let stuckJobs = try dbPool.read { db in
            try CopyJobRecord
                .filter([JobState.running.rawValue, JobState.suspended.rawValue].contains(Column("state")))
                .fetchAll(db)
        }

        var recoveredIds: [String] = []
        for job in stuckJobs {
            let destinations = try dbPool.read { db in
                try CopyDestinationRecord.filter(Column("jobId") == job.id).fetchAll(db)
            }

            try dbPool.write { db in
                let stuckTasks = try CopyTaskRecord
                    .filter(Column("jobId") == job.id)
                    .filter(
                        [TaskState.copying.rawValue, TaskState.verifying.rawValue].contains(Column("state"))
                    )
                    .fetchAll(db)
                for var task in stuckTasks {
                    task.state = .pending
                    try task.update(db)
                    let ctds = try CopyTaskDestinationRecord.filter(Column("taskId") == task.id).fetchAll(db)
                    for var ctd in ctds {
                        ctd.state = .pending
                        ctd.destXXH64 = nil
                        try ctd.update(db)
                    }
                }

                var updatedJob = job
                updatedJob.state = .paused
                try updatedJob.update(db)
            }

            // wah-copyd (M3): partials with a resume checkpoint are kept; any
            // other `.copying` file is a fragment with nothing to resume from.
            let keep = (try? dbPool.read { db in
                try Self.checkpointedPartialPaths(jobId: job.id, destinationRoots: destinations.map(\.rootPath), db: db)
            }) ?? []
            for destination in destinations {
                Self.deleteStrayCopyingFiles(under: URL(fileURLWithPath: destination.rootPath), keeping: keep)
            }
            // A crash mid-replace leaves the original under a hidden backup
            // name and an unverified copy at its path: put the original back.
            Self.restoreReplaceBackups(jobId: job.id, destinationRoots: destinations.map(\.rootPath), dbPool: dbPool)

            recoveredIds.append(job.id)
        }

        return recoveredIds
    }

    // MARK: - Test/UI helpers

    /// Polls until `jobId` reaches a terminal or paused state (`completed`, `failed`,
    /// `cancelled`, or `paused`), then returns it. Simplest-correct choice for M4,
    /// matching `waitUntilNoLongerActive` — see that method's doc for why polling was
    /// chosen over a continuation registry.
    public func awaitJob(jobId: String) async throws -> JobState {
        while true {
            let generation = changeGeneration
            guard let state = try await bundle.dbPool.read({ db in
                try CopyJobRecord.fetchOne(db, key: jobId)?.state
            }) else {
                throw CopyEngineError.jobNotFound(jobId)
            }
            switch state {
            case .completed, .failed, .cancelled, .paused:
                // The terminal row is written before runJob's tail finishes its
                // post-completion work (per-destination MHL manifests). Don't
                // hand the terminal state to the caller until the run has fully
                // returned, so "awaited job" implies "manifests on disk".
                if runningJobIds.contains(jobId) {
                    await waitForChange(since: generation)
                    continue
                }
                return state
            case .scheduled, .running, .suspended:
                // Every transition out of these states is followed by a
                // `notifyChange` (runJob's tail -> `finishRunning`, or
                // `requestStop`'s scheduled branch).
                await waitForChange(since: generation)
            }
        }
    }

    /// Waits until the engine's queue is empty and no job is running.
    public func waitUntilIdle() async {
        while isDriving || !runningJobIds.isEmpty || !queue.isEmpty {
            await waitForChange(since: changeGeneration)
        }
    }

    /// Test/UI helper (V2-M7): a snapshot of the scheduled queue's current
    /// order — ids waiting for their turn, excluding anything already
    /// running. Added alongside `moveScheduledJob` so its engine-level test
    /// can assert on order directly (rather than only inferring it from
    /// completion order/timestamps); noted per the milestone's "add a
    /// test-only accessor if needed" allowance.
    public func scheduledQueueOrder() -> [String] {
        queue
    }

    // MARK: - Running a job

    /// Runs one job to completion/pause/cancellation: marks it `.running` (bailing
    /// out immediately, as a no-op, if it isn't still `.scheduled` — e.g. it was
    /// cancelled while merely queued), processes every `.pending` task (bounded to
    /// `config.maxConcurrentFiles` concurrent files, stopping short of starting a new
    /// one once a stop is requested); V2-M5: if any task is left `.failed` and
    /// `job.maxRetries` allows another attempt, resets exactly those tasks (and all
    /// of their destinations, including any that already failed) to `.pending` and
    /// runs another pass, repeating until either no failures remain, retries are
    /// exhausted, or a stop is requested. Then writes the final state: `.paused`/
    /// `.cancelled`/`.suspended` if a stop was requested, else `.completed` if every
    /// task ended `.done`, else `.failed` with an `errorSummary` — and, only once the
    /// job has actually finished the run (`.completed` or `.failed`, never on a
    /// stop), settles each `copyDestination.status` and writes MHL manifests at
    /// every destination that ended up `.completed`.
    private func runJob(jobId: String) async {
        let dbPool = bundle.dbPool

        let shouldRun = (try? await dbPool.write { db -> Bool in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return false }
            guard job.state == .scheduled else { return false }
            job.state = .running
            job.startedAt = job.startedAt ?? Date()
            try job.update(db)
            return true
        }) ?? false
        guard shouldRun else { return }
        config.eventSink?(.jobState(jobId: jobId, state: .running, errorSummary: nil))

        // Reuse an existing flag if `pause`/`cancel` already raced ahead of us and
        // registered one (and possibly already set it) — never clobber that.
        let flag = stopFlags[jobId] ?? StopFlag()
        stopFlags[jobId] = flag

        var jobConfig = self.config
        jobConfig.shouldStop = { [flag] in flag.isSet() }

        // V2-M3/M5: every job's `hashAlgos`/`verifyMode`/`mode`/`maxRetries`/
        // `preserveAttributes` decides how its tasks are hashed/verified/retried
        // and which per-task routine drives them.
        let jobForRun: CopyJobRecord? = (try? await dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }) ?? nil
        let jobMode = jobForRun?.mode ?? .offload
        var hashAlgorithms = jobForRun.map { HashAlgoCSV.parse($0.hashAlgos) } ?? [.xxh64]
        // wah-copyd (M3): offload/index jobs check the source against the
        // card's own manifest, computing any algorithm it uses that the job
        // didn't ask for (e.g. a camera that writes MD5).
        let cardManifest: CardManifest? = (jobMode == .offload || jobMode == .index)
            ? jobForRun.flatMap { CardManifest.load(sourceRoot: URL(fileURLWithPath: $0.sourcePath)) }
            : nil
        for algo in cardManifest?.algorithms ?? [] where !hashAlgorithms.contains(algo) {
            hashAlgorithms.append(algo)
        }
        let verifyMode = jobForRun?.verifyMode ?? .standard
        let maxRetries = max(1, jobForRun?.maxRetries ?? 1)
        let preserveAttributes = jobForRun?.preserveAttributes ?? .datesPerms
        let overwrite = jobForRun?.overwrite ?? false

        let destinations = (try? await dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }) ?? []

        // Seed from already-done tasks so a resumed job's counters continue.
        let base = (try? await dbPool.read { db -> (Int64, Int) in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(sizeBytes), 0), COUNT(*) FROM copyTask WHERE jobId = ? AND state = ?",
                arguments: [jobId, TaskState.done.rawValue]
            )
            return (row?[0] ?? 0, row?[1] ?? 0)
        }) ?? (0, 0)
        let tracker = ProgressTracker(
            dbPool: dbPool, jobId: jobId, baseBytes: base.0, baseFiles: base.1, eventSink: jobConfig.eventSink
        )

        /// Runs one pass over exactly `passTasks`, bounded to
        /// `config.maxConcurrentFiles` concurrent files, dispatching each to the
        /// routine its job `mode` calls for. Shared by the initial pass and every
        /// retry pass below.
        /// wah-copyd (M2): a pass streams `.pending` tasks from the database in
        /// pages of `TaskPager.pageSize` (keyset-paginated by id) instead of
        /// materializing every task of a 250k-file job up front.
        func runPass() async {
            await withTaskGroup(of: Void.self) { group in
                let iterator = TaskPager(dbPool: dbPool, jobId: jobId)
                var inFlight = 0

                func startNext() {
                    guard !flag.isSet(), let task = iterator.next() else { return }
                    inFlight += 1
                    group.addTask {
                        // Per-file work blocks on disk I/O; keep it off the cooperative pool.
                        await BlockingIO.run { [jobConfig, hashAlgorithms] in
                            switch jobMode {
                            case .verify:
                                Self.runVerifyTask(
                                    task, dbPool: dbPool, config: jobConfig, hashAlgorithms: hashAlgorithms, tracker: tracker
                                )
                            case .mhlVerify:
                                Self.runMHLVerifyTask(task, dbPool: dbPool, config: jobConfig, tracker: tracker)
                            case .offload, .index:
                                Self.runTask(
                                    task, destinations: destinations, dbPool: dbPool, config: jobConfig,
                                    hashAlgorithms: hashAlgorithms, verifyMode: verifyMode,
                                    preserveAttributes: preserveAttributes, overwrite: overwrite,
                                    cardManifest: cardManifest, tracker: tracker
                                )
                            }
                        }
                    }
                }

                for _ in 0..<max(1, jobConfig.maxConcurrentFiles) {
                    startNext()
                }
                while inFlight > 0 {
                    await group.next()
                    inFlight -= 1
                    startNext()
                }
            }
        }

        await runPass()

        // V2-M5 retry policy: after the first pass, while tasks remain `.failed`
        // and `maxRetries` allows another attempt, reset exactly those tasks — and
        // ALL of their destinations, including ones that already failed — back
        // to `.pending`, bump each task's `attempt`, and run another pass. Stops
        // early the moment no failures remain, and respects a cooperative stop
        // between passes. wah-copyd (M2): failures are reset in pages, and the
        // next pass streams them back as `.pending` tasks.
        var attemptsUsed = 1
        while !flag.isSet(), attemptsUsed < maxRetries {
            let resetCount = (try? await Self.resetFailedTasksInPages(jobId: jobId, dbPool: dbPool)) ?? 0
            guard resetCount > 0 else { break }
            attemptsUsed += 1
            await runPass()
        }

        let stopTarget = pendingStopTarget[jobId]
        pendingStopTarget[jobId] = nil
        stopFlags[jobId] = nil

        // wah-copyd (M2): aggregates in SQL rather than loading every task.
        typealias Counts = (total: Int, done: Int, doneBytes: Int64, failed: Int)
        let counts: Counts = (try? await dbPool.read { db -> Counts in
            let row = try Row.fetchOne(db, sql: """
                SELECT COUNT(*),
                       COALESCE(SUM(state = ?), 0),
                       COALESCE(SUM(CASE WHEN state = ? THEN sizeBytes ELSE 0 END), 0),
                       COALESCE(SUM(state = ?), 0)
                FROM copyTask WHERE jobId = ?
                """, arguments: [TaskState.done.rawValue, TaskState.done.rawValue, TaskState.failed.rawValue, jobId])
            return (row?[0] ?? 0, row?[1] ?? 0, row?[2] ?? 0, row?[3] ?? 0)
        }) ?? (0, 0, 0, 0)
        let failedCount = counts.failed

        try? await dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            job.bytesDone = counts.doneBytes
            job.filesDone = counts.done
            if let stopTarget {
                job.state = stopTarget
                if stopTarget == .cancelled {
                    job.finishedAt = Date()
                }
            } else if failedCount == 0 {
                job.state = .completed
                job.finishedAt = Date()
            } else {
                job.state = .failed
                job.errorSummary = "\(failedCount) of \(counts.total) files failed"
                job.finishedAt = Date()
            }
            try job.update(db)
        }

        if stopTarget == .cancelled {
            Self.discardPartials(jobId: jobId, dbPool: dbPool)
        }

        // V2-M5: `copyDestination.status` is only ever settled once the job has
        // actually finished the run — `.completed` or `.failed` — never for a job
        // that landed on `.paused`/`.cancelled`/`.suspended` via `stopTarget`, whose
        // destinations stay `.pending` until it's resumed (or cancelled for good).
        // ASC-MHL manifest writing happens strictly after that settling, at every
        // destination that ended up `.completed` — using only ITS OWN verified
        // tasks, so a destination that partially failed never gets a manifest
        // entry for a file it doesn't actually have. Re-fetching the job here
        // (rather than branching on `stopTarget`/`failedCount` directly) keeps this
        // in sync with whatever was actually written above.
        if stopTarget == nil {
            try? await dbPool.write { db in
                for destination in destinations {
                    // wah-copyd (M2): a count over the (destinationId, state)
                    // index instead of fetching every row for this destination.
                    let unverified = try CopyTaskDestinationRecord
                        .filter(Column("destinationId") == destination.id)
                        .filter(Column("state") != TaskDestinationState.verified.rawValue)
                        .fetchCount(db)
                    guard var updated = try CopyDestinationRecord.fetchOne(db, key: destination.id) else { continue }
                    updated.status = unverified == 0 ? .completed : .failed
                    try updated.update(db)
                }
            }

            // V2-M8 `.perJob` sync policy: the ONE `F_FULLFSYNC` per destination
            // this policy defers from per-file time (see `CopyPipeline`'s EOF
            // flush, which only issues a cheap plain `fsync` under `.perJob`)
            // happens here instead — once, at job end, after every task has been
            // processed but strictly BEFORE any ASC-MHL manifest is written for
            // this job. Applied to every destination the job actually wrote to
            // (not only ones that ended up `.completed`): per-destination
            // independence means even a destination that failed may hold files
            // that DID verify and need the same durability guarantee. Opening the
            // destination ROOT directory itself (rather than tracking "the last
            // file renamed there") is the simplest correct fd to flush —
            // `F_FULLFSYNC` flushes the underlying device's write cache, not
            // anything specific to the fd's own file.
            if jobConfig.syncPolicy == .perJob, jobMode == .offload {
                for destination in destinations {
                    let fd = open(destination.rootPath, O_RDONLY)
                    if fd >= 0 {
                        jobConfig.syncOperations(fd, .fullSync)
                        close(fd)
                    }
                }
            }

            let finishedJob = try? await dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
            if let finishedJob, finishedJob.mode == .offload {
                // wah-copyd: every settled destination, `.failed` ones too —
                // the manifest is the proof of the copies that DID verify and
                // must not be lost because another file failed. Each one lists
                // only that destination's verified files.
                let settledDestinations = (try? await dbPool.read { db in
                    try CopyDestinationRecord
                        .filter(Column("jobId") == jobId)
                        .filter([DestinationStatus.completed.rawValue, DestinationStatus.failed.rawValue]
                            .contains(Column("status")))
                        .fetchAll(db)
                }) ?? []
                await Self.writeMHLManifests(
                    jobId: jobId, destinations: settledDestinations, operatorName: jobConfig.operatorName, dbPool: dbPool
                )
            }
        }

        // wah-copyd: announce the settled state only now — after destination
        // settling, the end-of-job flush and MHL writes — so a client that sees
        // `.completed` can rely on manifests being on disk.
        if let sink = jobConfig.eventSink,
           let settled = try? await dbPool.read({ db in try CopyJobRecord.fetchOne(db, key: jobId) }) {
            sink(.jobState(jobId: jobId, state: settled.state, errorSummary: settled.errorSummary))
        }
    }

    // MARK: - ASC-MHL manifest writing

    /// Best-effort ASC-MHL generation manifest write, once per settled
    /// destination (`.completed` or `.failed`), for a job that just finished
    /// the run (`.completed` OR `.failed`) in offload mode. wah-copyd widens
    /// V2-M5's "every destination that itself came through clean" to every
    /// destination with at least one verified file: the generation is the
    /// proof of the good copies and must not be lost because some other file
    /// failed. The destination (and job) status stays `.failed`.
    /// Each destination's manifest is built from ONLY that destination's own
    /// verified `copyTaskDestination` rows (never a job-wide `doneTasks` list),
    /// so a generation never lists a file that destination doesn't actually
    /// have verified — as in ASC-MHL, a generation records exactly the hashes
    /// created or verified in it. A `.failed` destination with no verified
    /// file gets no generation at all. When a retry later verifies the rest,
    /// the next generation lists them all (`action="verified"` for paths an
    /// earlier generation already recorded).
    ///
    /// A write failure at a given root must not flip that destination — or the
    /// job — back out of whatever it already settled on (the copy already
    /// succeeded and was verified there) — instead it's appended to
    /// `errorSummary` as a note. Simplest choice for M5: a plain string append
    /// rather than a structured per-root error list, since `errorSummary` is
    /// already a free-text column; appended onto whatever the job's normal
    /// settling already wrote there (e.g. a `.failed` job's "N of M files
    /// failed") rather than overwriting it.
    private static func writeMHLManifests(
        jobId: String,
        destinations: [CopyDestinationRecord],
        operatorName: String?,
        dbPool: DatabasePool
    ) async {
        guard !destinations.isEmpty else { return }

        let now = Date()
        let creatorInfo = MHLCreatorInfo(
            toolName: AppInfo.appName,
            toolVersion: MHLWriter.toolVersion,
            hostname: ProcessInfo.processInfo.hostName,
            creationDate: now,
            operatorName: operatorName
        )

        var failureNotes: [String] = []
        for destination in destinations {
            // Simplest choice for M5: `hashDate` is the manifest-write time for
            // every entry, since `CopyTaskRecord` doesn't carry its own per-task
            // hash timestamp. Every algorithm the job actually computed
            // (`task.extraHashes`, plus the always-present `sourceXXH64`) goes
            // into the manifest — `MHLWriter` emits one element per entry per
            // algorithm.
            // wah-copyd (M2): entries are streamed from a cursor, sorted by path,
            // straight into the generation file — no `[MHLEntry]` for the whole
            // destination, no giant `IN (...)` list of task ids.
            //
            // wah-copyd (copy plans): one ASC-MHL history per target folder the
            // plan wrote into (`targetBase`), with paths relative to that folder —
            // each folder has its own manifest.
            do {
                let bases = try await dbPool.read { db in
                    try String?.fetchAll(db, sql: """
                        SELECT DISTINCT t.targetBase FROM copyTaskDestination d
                        JOIN copyTask t ON t.id = d.taskId
                        WHERE d.destinationId = ? AND d.state = ?
                        ORDER BY t.targetBase
                        """, arguments: [destination.id, TaskDestinationState.verified.rawValue])
                }
                // An empty generation only for a clean destination (e.g. a
                // job with nothing to copy), never for a failed one.
                if bases.isEmpty, destination.status != .completed { continue }
                for base in bases.isEmpty ? [nil] : bases {
                    let manifestRoot = base.map { URL(fileURLWithPath: destination.rootPath).appendingPathComponent($0) }
                        ?? URL(fileURLWithPath: destination.rootPath)
                    _ = try MHLWriter.writeGeneration(destinationRoot: manifestRoot, creatorInfo: creatorInfo) { emit in
                        try dbPool.read { db in
                            let cursor = try Row.fetchCursor(db, sql: """
                                SELECT \(CopyTaskRecord.pathInTargetSQL) AS path, t.sizeBytes, t.sourceXXH64, t.extraHashes
                                FROM copyTaskDestination d
                                JOIN copyTask t ON t.id = d.taskId
                                WHERE d.destinationId = ? AND d.state = ? AND t.targetBase IS ?
                                ORDER BY path
                                """, arguments: [destination.id, TaskDestinationState.verified.rawValue, base])
                            while let row = try cursor.next() {
                                // Per-row pool: JSON decoding and date formatting
                                // autorelease Foundation objects.
                                try autoreleasepool {
                                    var hashes = ExtraHashesJSON.decode(row["extraHashes"])
                                    hashes[.xxh64] = (row["sourceXXH64"] as String?) ?? ""
                                    try emit(MHLEntry(
                                        relativePath: row["path"], sizeBytes: row["sizeBytes"],
                                        hashes: hashes, hashDate: now
                                    ))
                                }
                            }
                        }
                    }
                }
            } catch {
                failureNotes.append("MHL write failed at \(destination.rootPath): \(error)")
            }
        }

        guard !failureNotes.isEmpty else { return }
        let note = failureNotes.joined(separator: "; ")
        try? await dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            if let existing = job.errorSummary, !existing.isEmpty {
                job.errorSummary = existing + "; " + note
            } else {
                job.errorSummary = note
            }
            try job.update(db)
        }
    }

    // MARK: - Shared failed-task-reset (resume + V2-M5 automatic retry)

    /// Resets one `.failed` task to `.pending` for a redo — bumping `attempt`,
    /// clearing `errorMessage`, and resetting every one of its
    /// `copyTaskDestination` rows to `.pending` — shared by `resume` and
    /// `runJob`'s V2-M5 automatic retry loop. Per the milestone's "simplest
    /// correct" retry shape, EVERY destination is reset and redone, including
    /// one that already verified in a previous attempt (per-destination
    /// independence means a `.failed` task can have some destinations that
    /// already succeeded).
    ///
    /// A previous attempt may already have written a `fileInstance` row for a
    /// destination this reset is about to recopy. That row is kept: the copy
    /// it describes is still on disk, it marks the path as this task's own
    /// (so the redo may replace it without the job's `overwrite`), and a redo
    /// that fails there restores that very copy. `runTask` replaces the row
    /// when the redo verifies, so no duplicates are left behind. Must be
    /// called from inside a `dbPool.write` transaction (it takes the
    /// already-open `Database`, not the pool).
    /// Resets every `.failed` task of `jobId` for another attempt, a page at
    /// a time (each page its own short transaction). Returns how many.
    private static func resetFailedTasksInPages(jobId: String, dbPool: DatabasePool) async throws -> Int {
        var total = 0
        while true {
            let reset = try await dbPool.write { db -> Int in
                let page = try CopyTaskRecord
                    .filter(Column("jobId") == jobId)
                    .filter(Column("state") == TaskState.failed.rawValue)
                    .limit(TaskPager.pageSize)
                    .fetchAll(db)
                for task in page { _ = try resetFailedTaskForRetry(task, in: db) }
                return page.count
            }
            total += reset
            if reset < TaskPager.pageSize { return total }
        }
    }

    private static func resetFailedTaskForRetry(_ task: CopyTaskRecord, in db: Database) throws -> CopyTaskRecord {
        var task = task
        task.state = .pending
        task.attempt += 1
        task.errorMessage = nil
        try task.update(db)

        let ctds = try CopyTaskDestinationRecord.filter(Column("taskId") == task.id).fetchAll(db)
        for var ctd in ctds {
            ctd.state = .pending
            ctd.destXXH64 = nil
            try ctd.update(db)
        }

        return task
    }

    // MARK: - Per-task orchestration (runs off the actor, concurrently)

    /// Drives one task through copying/verifying and writes every resulting state
    /// transition to the database. Deliberately `nonisolated`-equivalent (a `static`
    /// function that only closes over `Sendable` values) so `runJob`'s `TaskGroup` can
    /// run up to `maxConcurrentFiles` of these truly concurrently instead of being
    /// serialized onto the actor's executor.
    private static func runTask(
        _ task: CopyTaskRecord,
        destinations: [CopyDestinationRecord],
        dbPool: DatabasePool,
        config: CopyEngineConfig,
        hashAlgorithms: [HashAlgorithm],
        verifyMode: VerifyMode,
        preserveAttributes: AttributePreservation,
        overwrite: Bool,
        cardManifest: CardManifest?,
        tracker: ProgressTracker
    ) {
        // 1. DB write BEFORE acting.
        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            t.state = .copying
            try t.update(db)
        }

        // wah-copyd (M3): what the scan saw (checked before copying) and any
        // resume checkpoint left by an earlier, interrupted attempt.
        // Existing targets: copies this task already placed and verified in an
        // earlier attempt of this job (its `fileInstance` rows) may be replaced
        // by a retry without `overwrite`; anything else needs the job option.
        let (checkpoint, scannedModDate, ownedPaths) = (try? dbPool.read {
            db -> (CopyTaskCheckpointRecord?, Date?, [String]) in
            let checkpoint = try CopyTaskCheckpointRecord.fetchOne(db, key: task.id)
            let file = try task.fileId.flatMap { try FileRecord.fetchOne(db, key: $0) }
            let owned = try task.fileId.map {
                try String.fetchAll(db, sql: "SELECT absolutePath FROM fileInstance WHERE fileId = ?", arguments: [$0])
            } ?? []
            return (checkpoint, file?.modDate, owned)
        }) ?? (nil, nil, [])
        let existingTargets = ExistingTargetPolicy(
            overwrite: overwrite,
            ownedPaths: Set(ownedPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }),
            backupTag: ExistingTargets.tag(for: task.id)
        )

        let targets = destinations.map { CopyDestinationTarget(destinationId: $0.id, rootPath: $0.rootPath) }
        let outcome = CopyPipeline.copyAndVerify(
            sourcePath: task.sourcePath,
            relativePath: task.destinationRelativePath,
            destinations: targets,
            hashAlgorithms: hashAlgorithms,
            verifyMode: verifyMode,
            preserveAttributes: preserveAttributes,
            config: config,
            expectedSource: ExpectedSource(size: task.sizeBytes, modDate: scannedModDate),
            resume: checkpoint.map(Self.resumePoint(from:)),
            existingTargets: existingTargets,
            onCheckpoint: { point in Self.saveCheckpoint(point, taskId: task.id, dbPool: dbPool) },
            onProgress: { tracker.addBytes($0) }
        )

        // The checkpoint only outlives this call when the partials were kept.
        if !(outcome.stopped && outcome.keptPartial) {
            Self.deleteCheckpoint(taskId: task.id, dbPool: dbPool)
        }

        if outcome.stopped {
            // Cooperative pause/cancel: the pipeline already deleted whatever partial
            // output it had created. The task (and its destinations) go back to
            // `pending` — not `failed` — for a from-scratch retry on resume. No
            // `tracker.fileCompleted()`: the file did not complete.
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .pending
                try t.update(db)
                for destination in destinations {
                    if var ctd = try CopyTaskDestinationRecord.fetchOne(
                        db,
                        key: ["taskId": task.id, "destinationId": destination.id]
                    ) {
                        ctd.state = .pending
                        ctd.destXXH64 = nil
                        try ctd.update(db)
                    }
                }
            }
            return
        }

        defer { tracker.fileCompleted() }

        // V2-M5: `writeFailure` is now only ever a whole-task failure — the SOURCE
        // itself couldn't be opened or read. Any destination-specific open/write/
        // rename problem instead shows up as a `!verified` entry in
        // `outcome.destinationResults` below, so its siblings aren't dragged down
        // with it.
        if let writeFailure = outcome.writeFailure {
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .failed
                t.errorMessage = writeFailure
                t.failureKind = outcome.failureKind?.rawValue
                try t.update(db)
            }
            config.eventSink?(.fileFinished(FileFinishedEvent(
                jobId: task.jobId, taskId: task.id, relativePath: task.relativePath, sizeBytes: task.sizeBytes,
                attempt: task.attempt, success: false, sourceHashes: [:], destinations: [], errorMessage: writeFailure,
                failureKind: outcome.failureKind?.rawValue, notes: outcome.notes
            )))
            return
        }

        // Source fully read and (fanned-out) written; move to verifying and persist
        // the source hashes (xxh64 in its own column, everything else as JSON)
        // before re-reading destinations.
        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            t.sourceXXH64 = outcome.sourceHash
            t.extraHashes = ExtraHashesJSON.encode(outcome.sourceHashes)
            t.state = .verifying
            try t.update(db)
        }

        let allVerified = outcome.destinationResults.allSatisfy { $0.verified }
        // wah-copyd (M3) source verification, part 3: if the card carries its
        // own ASC-MHL / MHL, the source must match it. Every copy can verify
        // against what was read and still be wrong if the card itself is.
        let manifestMismatch = cardManifest?.mismatch(path: task.relativePath, against: outcome.sourceHashes)
        // V2-M3: even if every destination verified, `.paranoid` mode's later
        // re-read of the source can still fail the task outright.
        let success = allVerified && outcome.paranoidMismatch == nil && manifestMismatch == nil

        try? dbPool.write { db in
            for result in outcome.destinationResults {
                guard var ctd = try CopyTaskDestinationRecord.fetchOne(
                    db,
                    key: ["taskId": task.id, "destinationId": result.destinationId]
                ) else { continue }
                ctd.state = result.verified ? .verified : .failed
                ctd.destXXH64 = result.hashes[.xxh64]
                try ctd.update(db)
            }

            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            // V2-M5: per-destination independence — the TASK is only `.done` once
            // every one of its destinations verified (unchanged rule), but a
            // sibling destination failing (open/write/rename OR verify-mismatch)
            // never erases what a surviving destination actually accomplished
            // below (its `fileInstance` row still gets written).
            if success {
                t.state = .done
                if !outcome.attributeNotes.isEmpty {
                    // Non-fatal: informational only, never turns a successful task
                    // into a failed one. Simplest place to surface it, since
                    // `copyTask` has no dedicated notes column.
                    t.errorMessage = outcome.attributeNotes.joined(separator: "; ")
                }
            } else if let paranoidMismatch = outcome.paranoidMismatch {
                t.state = .failed
                t.errorMessage = paranoidMismatch
                t.failureKind = FileFailureKind.paranoidMismatch.rawValue
            } else if let manifestMismatch, allVerified {
                t.state = .failed
                t.errorMessage = manifestMismatch
                t.failureKind = FileFailureKind.sourceManifestMismatch.rawValue
            } else {
                let failedResults = outcome.destinationResults.filter { !$0.verified }
                let details = failedResults.map { "\($0.rootPath) (\($0.errorMessage ?? "hash mismatch"))" }
                let refusedOnly = !failedResults.isEmpty && failedResults.allSatisfy { $0.failureKind == .targetExists }
                t.state = .failed
                t.errorMessage = refusedOnly
                    ? "not copied, file already exists at destination(s): \(details.joined(separator: ", "))"
                    : "verification failed at destination(s): \(details.joined(separator: ", "))"
                t.failureKind = (refusedOnly ? FileFailureKind.targetExists : .destination).rawValue
            }
            try t.update(db)

            // V2-M5: `fileInstance` rows are written per VERIFIED destination
            // regardless of whether a SIBLING destination failed — only a
            // destination that itself didn't verify gets no row. `file.xxh64`/
            // `hashedAt`/`fileHash` rows, meanwhile, describe the SOURCE file's
            // content and so are written independent of any destination's
            // outcome — even a task that ends up `.failed` on a destination
            // mismatch still leaves an accurate source hash on file.
            //
            // EXCEPT when `paranoidMismatch` is set: that specifically means the
            // SOURCE itself was caught having changed (or been misread) between
            // the two paranoid passes, so `outcome.sourceHash` no longer reliably
            // describes "the file" at all, and nothing here — no destination's
            // "verified" claim, no recorded source hash — can be trusted enough
            // to persist. This is the one case where a destination's own
            // successful byte-for-byte verification (against a since-suspect
            // source hash) is NOT the same kind of independence the milestone
            // calls for between MULTIPLE destinations — it's the whole
            // source that's in question, not one destination among several.
            if let fileId = t.fileId, outcome.paranoidMismatch == nil {
                let now = Date()
                for result in outcome.destinationResults where result.verified {
                    // An earlier attempt's row for the same copy (see
                    // `resetFailedTaskForRetry`) is superseded by this one.
                    _ = try FileInstanceRecord
                        .filter(Column("fileId") == fileId)
                        .filter(Column("absolutePath") == result.absolutePath)
                        .deleteAll(db)
                    try FileInstanceRecord(
                        id: UUID().uuidString,
                        fileId: fileId,
                        rootPath: result.rootPath,
                        absolutePath: result.absolutePath,
                        xxh64: result.hashes[.xxh64] ?? outcome.sourceHash,
                        verifiedAt: now,
                        status: .verified,
                        extraHashes: ExtraHashesJSON.encode(result.hashes)
                    ).insert(db)
                }
                if var file = try FileRecord.fetchOne(db, key: fileId) {
                    file.xxh64 = outcome.sourceHash
                    file.hashedAt = now
                    try file.update(db)
                }
                // fileHash rows for every requested algorithm (including
                // `xxh64`, which also lives on `file.xxh64`) — "last write
                // wins" via `INSERT OR REPLACE`, since a file can be
                // re-offloaded/re-indexed.
                for algo in hashAlgorithms {
                    guard let value = outcome.sourceHashes[algo] else { continue }
                    try FileHashRecord(fileId: fileId, algo: algo.rawValue, value: value, hashedAt: now)
                        .insert(db, onConflict: .replace)
                }
            }
        }

        if let sink = config.eventSink {
            let settled = try? dbPool.read { db in try CopyTaskRecord.fetchOne(db, key: task.id) }
            sink(.fileFinished(FileFinishedEvent(
                jobId: task.jobId,
                taskId: task.id,
                relativePath: task.relativePath,
                sizeBytes: task.sizeBytes,
                attempt: task.attempt,
                success: success,
                sourceHashes: Dictionary(uniqueKeysWithValues: outcome.sourceHashes.map { ($0.key.rawValue, $0.value) }),
                destinations: outcome.destinationResults.map {
                    FileFinishedEvent.Destination(
                        destinationId: $0.destinationId, rootPath: $0.rootPath,
                        verified: $0.verified, errorMessage: $0.errorMessage
                    )
                },
                errorMessage: success ? nil : (settled?.errorMessage ?? outcome.paranoidMismatch),
                failureKind: success ? nil : settled?.failureKind,
                resumedFromOffset: outcome.resumedFromOffset,
                notes: outcome.notes
            )))
        }
    }

    /// V2-M3: drives one `.verify`-job task — re-reading and re-hashing an
    /// existing `fileInstance` copy (`task.sourcePath` is that instance's
    /// `absolutePath`) and comparing against the baseline recorded when it
    /// was originally copied (`file.xxh64` / `fileHash` rows). Writes nothing
    /// to media; only ever reads. Reuses `CopyPipeline.copyAndVerify` with
    /// zero destinations — the same "hash-only read, nothing written" shape
    /// `.index` mode already relies on — so there's no second pipeline
    /// routine to keep in sync with the first.
    private static func runVerifyTask(
        _ task: CopyTaskRecord,
        dbPool: DatabasePool,
        config: CopyEngineConfig,
        hashAlgorithms: [HashAlgorithm],
        tracker: ProgressTracker
    ) {
        // 1. DB write BEFORE acting.
        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            t.state = .verifying
            try t.update(db)
        }

        let outcome = CopyPipeline.copyAndVerify(
            sourcePath: task.sourcePath,
            relativePath: task.relativePath,
            destinations: [],
            hashAlgorithms: hashAlgorithms,
            verifyMode: .standard,
            config: config,
            onProgress: { tracker.addBytes($0) }
        )

        if outcome.stopped {
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .pending
                try t.update(db)
            }
            return
        }

        defer { tracker.fileCompleted() }

        func fetchInstance(_ db: Database) throws -> FileInstanceRecord? {
            guard let fileId = task.fileId else { return nil }
            return try FileInstanceRecord
                .filter(Column("fileId") == fileId)
                .filter(Column("absolutePath") == task.sourcePath)
                .fetchOne(db)
        }

        if let writeFailure = outcome.writeFailure {
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .failed
                t.errorMessage = writeFailure
                try t.update(db)
                if var instance = try fetchInstance(db) {
                    instance.status = .failed
                    try instance.update(db)
                }
            }
            return
        }

        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }

            // Compare every requested algorithm's re-read value against its
            // stored baseline (`file.xxh64` for `.xxh64`, a `fileHash` row for
            // everything else) — an algorithm with no baseline on file (this
            // asset was never hashed with it) is skipped rather than treated
            // as a mismatch.
            var mismatchedAlgo: HashAlgorithm?
            if let fileId = t.fileId {
                let file = try FileRecord.fetchOne(db, key: fileId)
                for algo in hashAlgorithms {
                    guard let rereadValue = outcome.sourceHashes[algo] else { continue }
                    let baseline: String?
                    if algo == .xxh64 {
                        baseline = file?.xxh64
                    } else {
                        baseline = try FileHashRecord.fetchOne(db, key: ["fileId": fileId, "algo": algo.rawValue])?.value
                    }
                    if let baseline, baseline != rereadValue {
                        mismatchedAlgo = algo
                        break
                    }
                }
            }

            if let mismatchedAlgo {
                t.state = .failed
                t.errorMessage = "verify mismatch (\(mismatchedAlgo.rawValue))"
                try t.update(db)
                if var instance = try fetchInstance(db) {
                    instance.status = .failed
                    try instance.update(db)
                }
            } else {
                t.state = .done
                t.extraHashes = ExtraHashesJSON.encode(outcome.sourceHashes)
                try t.update(db)
                if var instance = try fetchInstance(db) {
                    instance.verifiedAt = Date()
                    try instance.update(db)
                }
            }
        }
    }

    /// V2-M4: drives one `.mhlVerify`-job task — checking a file on disk
    /// (`task.sourcePath`, under the manifest's verify root) against the
    /// hashes an EXTERNAL manifest recorded for it, stashed on the task
    /// itself at job-creation time (`sourceXXH64` / `extraHashes` — there's
    /// no `file`/`fileHash` baseline to compare against, since this job has
    /// no `assetId`). Writes nothing; only ever reads. Per the milestone: a
    /// missing file fails immediately as `"missing"`; a size mismatch fails
    /// immediately without ever hashing; otherwise the file is hashed with
    /// whichever manifest algorithms it actually has an expected value for.
    private static func runMHLVerifyTask(
        _ task: CopyTaskRecord,
        dbPool: DatabasePool,
        config: CopyEngineConfig,
        tracker: ProgressTracker
    ) {
        // 1. DB write BEFORE acting.
        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            t.state = .verifying
            try t.update(db)
        }

        func fail(_ message: String) {
            tracker.fileCompleted()
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .failed
                t.errorMessage = message
                try t.update(db)
            }
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: task.sourcePath) else {
            fail("missing")
            return
        }

        if let attributes = try? fm.attributesOfItem(atPath: task.sourcePath),
           let actualSize = attributes[.size] as? Int64,
           actualSize != task.sizeBytes {
            fail("size mismatch (expected \(task.sizeBytes), found \(actualSize))")
            return
        }

        var expectedHashes = ExtraHashesJSON.decode(task.extraHashes)
        if let sourceXXH64 = task.sourceXXH64 {
            expectedHashes[.xxh64] = sourceXXH64
        }
        // Only re-hash with algorithms the manifest actually gave an
        // expected value for; fall back to `.xxh64` alone (still hashing,
        // even with nothing to compare) if the manifest entry had no
        // recognized hash at all — simplest choice, keeps the task from
        // silently auto-passing.
        let algosToCheck = HashAlgorithm.allCases.filter { expectedHashes[$0] != nil }
        let hashAlgorithms = algosToCheck.isEmpty ? [.xxh64] : algosToCheck

        let outcome = CopyPipeline.copyAndVerify(
            sourcePath: task.sourcePath,
            relativePath: task.relativePath,
            destinations: [],
            hashAlgorithms: hashAlgorithms,
            verifyMode: .standard,
            config: config,
            onProgress: { tracker.addBytes($0) }
        )

        if outcome.stopped {
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .pending
                try t.update(db)
            }
            return
        }

        defer { tracker.fileCompleted() }

        if let writeFailure = outcome.writeFailure {
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .failed
                t.errorMessage = writeFailure
                try t.update(db)
            }
            return
        }

        let mismatchedAlgo = hashAlgorithms.first { expectedHashes[$0] != nil && outcome.sourceHashes[$0] != expectedHashes[$0] }

        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            if let mismatchedAlgo {
                t.state = .failed
                t.errorMessage = "hash mismatch (\(mismatchedAlgo.rawValue))"
            } else {
                t.state = .done
                t.extraHashes = ExtraHashesJSON.encode(outcome.sourceHashes)
                t.sourceXXH64 = outcome.sourceHashes[.xxh64]
            }
            try t.update(db)
        }
    }
}

/// wah-copyd (M2): streams a job's `.pending` tasks in id order, one page at a
/// time. Keyset pagination (`id > lastId`) means tasks that change state while
/// the pass runs are neither skipped nor repeated. Only touched from the
/// pass's own task-group body, so it needs no locking.
final class TaskPager: @unchecked Sendable {
    static let pageSize = 1_000

    private let dbPool: DatabasePool
    private let jobId: String
    private var page: [CopyTaskRecord] = []
    private var index = 0
    private var lastId: String?
    private var exhausted = false

    init(dbPool: DatabasePool, jobId: String) {
        self.dbPool = dbPool
        self.jobId = jobId
    }

    func next() -> CopyTaskRecord? {
        if index >= page.count {
            guard !exhausted else { return nil }
            let lastId = lastId
            page = (try? dbPool.read { db in
                var request = CopyTaskRecord
                    .filter(Column("jobId") == jobId)
                    .filter(Column("state") == TaskState.pending.rawValue)
                if let lastId { request = request.filter(Column("id") > lastId) }
                return try request.order(Column("id")).limit(Self.pageSize).fetchAll(db)
            }) ?? []
            index = 0
            exhausted = page.count < Self.pageSize
            self.lastId = page.last?.id
            guard !page.isEmpty else { return nil }
        }
        defer { index += 1 }
        return page[index]
    }
}
