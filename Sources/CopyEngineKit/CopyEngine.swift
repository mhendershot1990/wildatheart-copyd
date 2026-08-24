import Foundation
import GRDB
import LibraryKit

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

    /// Ids of jobs waiting for their turn on the serial queue, in the order `start`
    /// (or `resume`) was called.
    private var queue: [String] = []

    /// The job id currently being driven through `runJob`, if any.
    private var runningJobId: String?

    /// `true` while a driver `Task` is actively draining `queue`. Guards against
    /// starting a second driver when `start` is called while one is already running.
    private var isDriving = false

    /// Per-job stop flags, present only while that job is actually running.
    private var stopFlags: [String: StopFlag] = [:]

    /// Set by `pause`/`cancel` for a currently-running job, before the stop flag is
    /// set. `runJob`'s tail reads this once its task group drains to decide whether
    /// to land on `.paused`/`.cancelled` instead of `.completed`/`.failed`.
    private var pendingStopTarget: [String: JobState] = [:]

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
    public func createJob(
        source: URL,
        destinations: [URL],
        label: String,
        targetFolderId: String,
        mode: JobMode,
        hashAlgos: [HashAlgorithm] = [.xxh64],
        verifyMode: VerifyMode = .standard
    ) throws -> String {
        let scanned = try FileScanner.scan(root: source)
        let detectedClips = ClipDetector.detect(files: scanned)
        // V2-M2: a shallow scan of `source` itself (never the already-scanned
        // file list — `CardDetector` needs directory *names* `FileScanner` may
        // not even have descended into) decides whether this is a recognized
        // camera card, and if so, which vendor/reel.
        let cardDetection = CardDetector.detect(root: source)
        let sourceVolumeIdentity = Self.volumeIdentity(for: source)
        let bytesTotal = scanned.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let filesTotal = scanned.count
        let now = Date()
        let jobId = UUID().uuidString
        let assetId = UUID().uuidString

        try bundle.dbPool.write { db in
            // V2-M2: `.cameraCard` vs `.folder` now comes from `CardDetector`
            // rather than always being `.folder` (v1's "simplest option" until
            // this milestone had the detection logic to do otherwise).
            let asset = AssetRecord(
                id: assetId,
                folderId: targetFolderId,
                name: source.lastPathComponent,
                kind: cardDetection.isCameraCard ? .cameraCard : .folder,
                originVolumeName: sourceVolumeIdentity.name,
                originVolumeUUID: sourceVolumeIdentity.uuid,
                originPath: source.path,
                registeredAt: now,
                registrationMode: mode == .offload ? .offload : .indexed,
                totalBytes: bytesTotal,
                fileCount: filesTotal,
                cameraVendor: cardDetection.vendor,
                reelName: cardDetection.reelName
            )
            try asset.insert(db)

            // V2-M1: write every detected clip's `clip` row BEFORE the `file`
            // rows that reference it (`file.clipId` is a foreign key), and
            // build the lookups `initialThumbState` below needs: which
            // relative path belongs to which clip, and — for image
            // sequences only — which single member is the "middle frame"
            // that actually gets thumbnailed.
            var clipIdByRelativePath: [String: String] = [:]
            var imageSequenceMemberPaths: Set<String> = []
            var middleFrameRelativePaths: Set<String> = []
            for detected in detectedClips {
                let clipId = UUID().uuidString
                try ClipRecord(
                    id: clipId,
                    assetId: assetId,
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

            var fileIds: [String: String] = [:] // relativePath -> file id
            for scannedFile in scanned {
                let fileId = UUID().uuidString
                fileIds[scannedFile.relativePath] = fileId
                try FileRecord(
                    id: fileId,
                    assetId: assetId,
                    relativePath: scannedFile.relativePath,
                    fileName: scannedFile.fileName,
                    ext: scannedFile.ext,
                    sizeBytes: scannedFile.sizeBytes,
                    modDate: scannedFile.modDate,
                    mediaKind: scannedFile.mediaKind,
                    clipId: clipIdByRelativePath[scannedFile.relativePath],
                    thumbState: Self.initialThumbState(
                        for: scannedFile,
                        imageSequenceMemberPaths: imageSequenceMemberPaths,
                        middleFrameRelativePaths: middleFrameRelativePaths
                    )
                ).insert(db)
            }

            try CopyJobRecord(
                id: jobId,
                createdAt: now,
                label: label,
                state: .scheduled,
                mode: mode,
                sourcePath: source.path,
                sourceVolumeUUID: sourceVolumeIdentity.uuid,
                assetId: assetId,
                bytesTotal: bytesTotal,
                filesTotal: filesTotal,
                hashAlgos: HashAlgoCSV.join(hashAlgos),
                verifyMode: verifyMode
            ).insert(db)

            var destinationIds: [String] = []
            for destination in destinations {
                let destinationId = UUID().uuidString
                destinationIds.append(destinationId)
                let destinationVolumeUUID = Self.volumeIdentity(for: destination).uuid
                try CopyDestinationRecord(
                    id: destinationId, jobId: jobId, rootPath: destination.path, volumeUUID: destinationVolumeUUID
                ).insert(db)
            }

            for scannedFile in scanned {
                let taskId = UUID().uuidString
                try CopyTaskRecord(
                    id: taskId,
                    jobId: jobId,
                    fileId: fileIds[scannedFile.relativePath],
                    sourcePath: source.appendingPathComponent(scannedFile.relativePath).path,
                    relativePath: scannedFile.relativePath,
                    sizeBytes: scannedFile.sizeBytes,
                    state: .pending
                ).insert(db)

                for destinationId in destinationIds {
                    try CopyTaskDestinationRecord(
                        taskId: taskId,
                        destinationId: destinationId,
                        state: .pending
                    ).insert(db)
                }
            }
        }

        return jobId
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
    public func createVerifyJob(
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
    public func createMHLVerifyJob(manifestURL: URL, label: String) throws -> String {
        let (root, manifest) = try Self.resolveMHLManifest(at: manifestURL)
        let jobId = UUID().uuidString
        let now = Date()

        let manifestPaths = Set(manifest.entries.map(\.relativePath))
        let scanned = (try? FileScanner.scan(root: root)) ?? []
        let extraPaths = scanned.map(\.relativePath).filter { !manifestPaths.contains($0) }.sorted()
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
                errorSummary: Self.extrasSummary(extraPaths),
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

    // MARK: - Serial queue

    /// Enqueues `jobId` to run and returns immediately — it does not wait for the
    /// job to reach any particular state. Jobs run strictly one at a time, in the
    /// order `start`/`resume` was called for them: this one runs as soon as it's
    /// next in line, or immediately if the queue is empty. Throws `.jobNotFound` if
    /// no such job exists; otherwise never waits on the job itself, only on the
    /// (fast) existence check.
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
        guard !isDriving else { return }
        isDriving = true
        Task { await self.driveQueue() }
    }

    /// Runs every queued job to completion (or pause/cancel), one at a time, in FIFO
    /// order, until the queue is empty.
    private func driveQueue() async {
        while !queue.isEmpty {
            let jobId = queue.removeFirst()
            runningJobId = jobId
            await runJob(jobId: jobId)
            runningJobId = nil
        }
        isDriving = false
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
        enum Branch { case wasScheduled, wasRunning, alreadyStopping, terminal, missing }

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
            case .paused, .cancelled, .failed, .completed:
                return .terminal
            }
        }) ?? .missing

        switch branch {
        case .wasScheduled:
            queue.removeAll { $0 == jobId }

        case .wasRunning, .alreadyStopping:
            // Last-writer-wins if pause and cancel race: whichever call observes
            // `.running`/`.suspended` last decides the eventual terminal state.
            pendingStopTarget[jobId] = target
            let flag = stopFlags[jobId] ?? StopFlag()
            stopFlags[jobId] = flag
            flag.set()
            await waitUntilNoLongerActive(jobId: jobId)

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
    private func waitUntilNoLongerActive(jobId: String) async {
        while runningJobId == jobId {
            try? await Task.sleep(nanoseconds: 5_000_000)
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
            for var task in failedTasks {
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
            }

            job.state = .scheduled
            job.finishedAt = nil
            try job.update(db)
        }

        queue.append(jobId)
        kickDriver()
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

            for destination in destinations {
                Self.deleteStrayCopyingFiles(under: URL(fileURLWithPath: destination.rootPath))
            }

            recoveredIds.append(job.id)
        }

        return recoveredIds
    }

    private static func deleteStrayCopyingFiles(under root: URL) {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return
        }
        for case let url as URL in enumerator where url.pathExtension == "copying" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Test/UI helpers

    /// Polls until `jobId` reaches a terminal or paused state (`completed`, `failed`,
    /// `cancelled`, or `paused`), then returns it. Simplest-correct choice for M4,
    /// matching `waitUntilNoLongerActive` — see that method's doc for why polling was
    /// chosen over a continuation registry.
    public func awaitJob(jobId: String) async throws -> JobState {
        while true {
            guard let state = try await bundle.dbPool.read({ db in
                try CopyJobRecord.fetchOne(db, key: jobId)?.state
            }) else {
                throw CopyEngineError.jobNotFound(jobId)
            }
            switch state {
            case .completed, .failed, .cancelled, .paused:
                return state
            case .scheduled, .running, .suspended:
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }

    /// Waits until the engine's serial queue is empty and no job is running.
    public func waitUntilIdle() async {
        while isDriving || runningJobId != nil || !queue.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - Running a job

    /// Runs one job to completion/pause/cancellation: marks it `.running` (bailing
    /// out immediately, as a no-op, if it isn't still `.scheduled` — e.g. it was
    /// cancelled while merely queued), processes every `.pending` task (bounded to
    /// `config.maxConcurrentFiles` concurrent files, stopping short of starting a new
    /// one once a stop is requested), then writes the final state: `.paused`/
    /// `.cancelled` if `pause`/`cancel` requested a stop, else `.completed` if every
    /// task ended `.done`, else `.failed` with an `errorSummary`.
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

        // Reuse an existing flag if `pause`/`cancel` already raced ahead of us and
        // registered one (and possibly already set it) — never clobber that.
        let flag = stopFlags[jobId] ?? StopFlag()
        stopFlags[jobId] = flag

        var jobConfig = self.config
        jobConfig.shouldStop = { [flag] in flag.isSet() }

        // V2-M3: every job's `hashAlgos`/`verifyMode`/`mode` decides how its
        // tasks are hashed/verified and which per-task routine drives them.
        let jobForRun: CopyJobRecord? = (try? await dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }) ?? nil
        let jobMode = jobForRun?.mode ?? .offload
        let hashAlgorithms = jobForRun.map { HashAlgoCSV.parse($0.hashAlgos) } ?? [.xxh64]
        let verifyMode = jobForRun?.verifyMode ?? .standard

        let tasks = (try? await dbPool.read { db in
            try CopyTaskRecord
                .filter(Column("jobId") == jobId)
                .filter(Column("state") == TaskState.pending.rawValue)
                .order(Column("id"))
                .fetchAll(db)
        }) ?? []
        let destinations = (try? await dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }) ?? []

        let tracker = ProgressTracker(dbPool: dbPool, jobId: jobId)

        await withTaskGroup(of: Void.self) { group in
            var iterator = tasks.makeIterator()
            var inFlight = 0

            func startNext() {
                guard !flag.isSet(), let task = iterator.next() else { return }
                inFlight += 1
                group.addTask {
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
                            hashAlgorithms: hashAlgorithms, verifyMode: verifyMode, tracker: tracker
                        )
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

        let stopTarget = pendingStopTarget[jobId]
        pendingStopTarget[jobId] = nil
        stopFlags[jobId] = nil

        let finalTasks = (try? await dbPool.read { db in
            try CopyTaskRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }) ?? []
        let doneTasks = finalTasks.filter { $0.state == .done }
        let failedCount = finalTasks.filter { $0.state == .failed }.count

        try? await dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            job.bytesDone = doneTasks.reduce(Int64(0)) { $0 + $1.sizeBytes }
            job.filesDone = doneTasks.count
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
                job.errorSummary = "\(failedCount) of \(finalTasks.count) files failed"
                job.finishedAt = Date()
            }
            try job.update(db)
        }

        // ASC-MHL manifest writing happens strictly after the job row above is
        // already committed as `.completed` — the copy itself is the source of
        // truth; the manifest is best-effort metadata layered on top. Re-fetching
        // here (rather than branching on `stopTarget`/`failedCount` directly) keeps
        // this in sync with whatever `runJob` actually wrote, including the
        // `.offload`-only restriction.
        let finishedJob = try? await dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
        if let finishedJob, finishedJob.state == .completed, finishedJob.mode == .offload {
            await Self.writeMHLManifests(jobId: jobId, doneTasks: doneTasks, destinations: destinations, dbPool: dbPool)
        }
    }

    // MARK: - ASC-MHL manifest writing

    /// Best-effort ASC-MHL generation manifest write, once per destination root, for
    /// a job that just landed on `.completed` in offload mode. A write failure at a
    /// given root must not flip the job back out of `.completed` (the copy already
    /// succeeded and was verified) — instead it's appended to `errorSummary` as a
    /// note. Simplest choice for M5: a plain string append rather than a structured
    /// per-root error list, since `errorSummary` is already a free-text column.
    private static func writeMHLManifests(
        jobId: String,
        doneTasks: [CopyTaskRecord],
        destinations: [CopyDestinationRecord],
        dbPool: DatabasePool
    ) async {
        guard !destinations.isEmpty else { return }

        let now = Date()
        let creatorInfo = MHLCreatorInfo(
            toolName: AppInfo.appName,
            toolVersion: MHLWriter.toolVersion,
            hostname: ProcessInfo.processInfo.hostName,
            creationDate: now
        )
        // Simplest choice for M5: `hashDate` is the manifest-write time for every
        // entry, since `CopyTaskRecord` doesn't carry its own per-task hash
        // timestamp (only `FileRecord.hashedAt` does, and tasks/files are a
        // many-to-... actually one-to-one here, but re-fetching each file just for
        // this timestamp isn't worth it for a metadata-only manifest).
        //
        // V2-M4: every algorithm the job actually computed (`task.extraHashes`,
        // plus the always-present `sourceXXH64`) goes into the manifest now, not
        // just `xxh64` — `MHLWriter` emits one element per entry per algorithm.
        let entries = doneTasks.map { task in
            var hashes = ExtraHashesJSON.decode(task.extraHashes)
            hashes[.xxh64] = task.sourceXXH64 ?? ""
            return MHLEntry(relativePath: task.relativePath, sizeBytes: task.sizeBytes, hashes: hashes, hashDate: now)
        }

        var failureNotes: [String] = []
        for destination in destinations {
            do {
                _ = try MHLWriter.writeGeneration(
                    destinationRoot: URL(fileURLWithPath: destination.rootPath),
                    entries: entries,
                    creatorInfo: creatorInfo
                )
            } catch {
                failureNotes.append("MHL write failed at \(destination.rootPath): \(error)")
            }
        }

        guard !failureNotes.isEmpty else { return }
        let note = "completed; " + failureNotes.joined(separator: "; ")
        try? await dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            job.errorSummary = note
            try job.update(db)
        }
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
        tracker: ProgressTracker
    ) {
        // 1. DB write BEFORE acting.
        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            t.state = .copying
            try t.update(db)
        }

        let targets = destinations.map { CopyDestinationTarget(destinationId: $0.id, rootPath: $0.rootPath) }
        let outcome = CopyPipeline.copyAndVerify(
            sourcePath: task.sourcePath,
            relativePath: task.relativePath,
            destinations: targets,
            hashAlgorithms: hashAlgorithms,
            verifyMode: verifyMode,
            config: config,
            onProgress: { tracker.addBytes($0) }
        )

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

        if let writeFailure = outcome.writeFailure {
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .failed
                t.errorMessage = writeFailure
                try t.update(db)
            }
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
        // V2-M3: even if every destination verified, `.paranoid` mode's later
        // re-read of the source can still fail the task outright.
        let success = allVerified && outcome.paranoidMismatch == nil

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
            if success {
                t.state = .done
            } else if let paranoidMismatch = outcome.paranoidMismatch {
                t.state = .failed
                t.errorMessage = paranoidMismatch
            } else {
                let failedResults = outcome.destinationResults.filter { !$0.verified }
                let details = failedResults.map { "\($0.rootPath) (\($0.errorMessage ?? "hash mismatch"))" }
                t.state = .failed
                t.errorMessage = "verification failed at destination(s): \(details.joined(separator: ", "))"
            }
            try t.update(db)

            // Only a fully-verified, non-paranoid-mismatched task creates
            // fileInstance rows / updates the file's hash — a partially-failed
            // task is a task-level failure, full stop, even if some of its
            // destinations did verify.
            if success, let fileId = t.fileId {
                let now = Date()
                for result in outcome.destinationResults {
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
