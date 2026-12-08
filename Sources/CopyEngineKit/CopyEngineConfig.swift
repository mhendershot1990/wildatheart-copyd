import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// V2-M8: how aggressively `CopyPipeline`/`CopyEngine` flush destination
/// writes to physical media. `F_FULLFSYNC` (macOS's real "flush the drive's
/// own write cache" primitive — plain `fsync(2)` only orders data through
/// the OS page cache, not necessarily onto the platter/flash behind it) is
/// comparatively expensive (10-100ms+ on a spinning/USB/Thunderbolt drive):
/// issuing one per file per destination is the single biggest throughput
/// killer measured on real offload targets (111k flushes for a 55k-file
/// day). See `CopyPipeline.copyAndVerify` and `CopyEngine.runJob` for where
/// each case actually issues its flush(es).
public enum SyncPolicy: String, Sendable, CaseIterable {
    /// One `F_FULLFSYNC` per destination file, before it's renamed into
    /// place. Safest option — exactly v1/M4-M7's behavior — for users
    /// copying onto media they don't trust to report write completion
    /// honestly, or who need every file provably durable the moment it's
    /// verified.
    case perFile

    /// DEFAULT. A cheap, plain `fsync(2)` per destination file (orders that
    /// file's data out to the drive without waiting for the physical flush)
    /// plus exactly ONE `F_FULLFSYNC` per destination at the very end of the
    /// job — after every task has been processed, before ASC-MHL manifests
    /// are written.
    ///
    /// Crash-consistency tradeoff (deliberate, per the milestone): between
    /// a file's rename and that end-of-job flush, a crash can in principle
    /// lose that file's just-written bytes even though it's already sitting
    /// at its final name — `fsync` alone only guarantees the OS has handed
    /// the data to the drive, not that the drive's own write cache has
    /// committed it to nonvolatile media. This is an acceptable tradeoff
    /// because a task is never `.done` until its VERIFY pass re-reads the
    /// destination file and its hash matches — but that re-read can be
    /// satisfied out of the OS page cache rather than forcing a trip to the
    /// physical device, so `.done` under `.perJob` is still a strictly
    /// weaker durability guarantee than `.perFile`'s "every file's bytes
    /// provably reached the drive before verify even starts." Crash
    /// recovery (`CopyEngine.recoverInterruptedJobs`) resets any task still
    /// `.copying`/`.verifying` to `.pending` regardless of policy; the
    /// residual risk this tradeoff accepts is narrower — a task that
    /// reached `.done` this run, whose destination bytes nonetheless never
    /// made it past a drive's write cache before power loss. That would
    /// only surface later, on an explicit `.verify`/`.mhlVerify` re-check.
    case perJob

    /// Close only — no flush of any kind, at any point. For scratch/speed
    /// runs where durability doesn't matter (e.g. a disposable local test
    /// copy).
    case none
}

/// V2-M8: the two flush primitives `SyncPolicy` can issue against an open
/// destination file descriptor.
public enum SyncCall: Sendable, Equatable {
    /// Plain `fsync(2)`.
    case fsync
    /// macOS's `fcntl(fd, F_FULLFSYNC)`.
    case fullSync
}

/// Tunables and test hooks for a `CopyEngine`.
public struct CopyEngineConfig: Sendable {
    /// Read/write chunk size for the streaming copy+hash loop.
    public var chunkSize: Int

    /// How many files a running job copies concurrently. V2-M8: default
    /// raised `2` -> `4` (disk-bound; `AppSettings` already lets users tune
    /// it further).
    public var maxConcurrentFiles: Int

    /// V2-M5: how many jobs `CopyEngine`'s driver may run at once, provided
    /// their volume sets (source + every destination) are pairwise disjoint
    /// with every other currently-running job's. Default `3`. `1` exactly
    /// reproduces v1/M4's strictly-serial queue.
    public var maxConcurrentJobs: Int

    /// V2-M8: which flush policy `CopyPipeline`/`CopyEngine` uses for
    /// destination writes. Default `.perJob` — see `SyncPolicy` for the
    /// full tradeoff.
    public var syncPolicy: SyncPolicy

    /// V2-M8 test hook: the actual `fsync`/`F_FULLFSYNC` call issued against
    /// a destination file descriptor, per `syncPolicy`. Defaults to really
    /// issuing the requested syscall; tests substitute a recording closure
    /// to assert exactly which calls (and how many) each `SyncPolicy` case
    /// produces, without needing to observe real flush timing.
    public var syncOperations: @Sendable (Int32, SyncCall) -> Void

    /// V2-M8: when `true`, `CopyEngine`'s parallel-job scheduler ignores a
    /// candidate job's SOURCE volume when checking disjointness against
    /// already-running jobs — only destinations still have to be disjoint.
    /// Lets two jobs reading the same card (or the same source volume more
    /// generally) run at once, provided their destinations don't overlap.
    /// Default `false` (a shared source still forces serialization, as in
    /// every prior milestone) — this is an explicit opt-in for users who
    /// know their source media can sustain multiple concurrent readers.
    public var allowSharedSourceParallelJobs: Bool

    /// Test hook: called with each destination's final file URL after it has been
    /// renamed into place but before it is re-read for verification. Tests use this
    /// to corrupt a destination file and exercise the verify-failure path.
    public var preVerifyHook: (@Sendable (URL) -> Void)?

    /// V2-M5 test hook: called with a destination's would-be final file URL
    /// before `CopyPipeline` even attempts to open/create it for a given
    /// file. Returning `true` forces that one destination to fail as if its
    /// open/write/rename genuinely failed — the simplest way for a test to
    /// exercise the per-destination-independence path (one destination
    /// failing while its siblings continue) deterministically, without
    /// actually breaking a directory's permissions. `nil` (the default)
    /// never forces a failure.
    public var destinationWriteFailureHook: (@Sendable (URL) -> Bool)?

    /// V2-M5 test hook: maps a root path (a job's source, or one of its
    /// destinations) to a synthetic volume-identity string, overriding
    /// `CopyEngine`'s real `URLResourceValues`-based volume lookup used to
    /// decide whether two jobs' volume sets are disjoint. Real temp
    /// directories in test fixtures all resolve to the same boot-volume
    /// UUID regardless of path, which would make every job's volume set
    /// identical and defeat any parallelism test; this hook lets a test
    /// assign distinct (or, to prove serialization, identical) synthetic
    /// volume ids per root path instead. `nil` (the default) always uses the
    /// real lookup.
    public var volumeIdentityOverride: (@Sendable (String) -> String)?

    /// Consulted between chunks (in both the copy loop and the verify loop) so
    /// `CopyEngine.pause`/`cancel` can interrupt an in-progress file cooperatively.
    /// `CopyEngine` overwrites this per job with a closure that checks that job's own
    /// stop flag before running it — any value set here directly is only meaningful
    /// if `CopyPipeline` is driven outside `CopyEngine` (e.g. in a unit test).
    public var shouldStop: @Sendable () -> Bool

    /// Test hook: called once after every chunk is read/written during the copy loop
    /// and once after every chunk read during each destination's verify loop. Lets
    /// tests coordinate deterministically with an in-progress copy (e.g. block a
    /// specific chunk to force a pause/cancel to land while a file is in flight).
    public var onChunk: (@Sendable () -> Void)?

    /// V2-M3 test hook: called with the source file's URL once every destination
    /// has already verified, immediately before `.paranoid` verify mode re-reads
    /// the source from disk for its second hash pass. Tests use this to mutate
    /// the source in between the two passes and exercise the paranoid-mismatch
    /// path. Never called in `.standard` verify mode.
    public var preSourceReReadHook: (@Sendable (URL) -> Void)?

    /// V2-M5: `AppSettings.operatorName`, plumbed through so `CopyEngine`'s
    /// ASC-MHL manifest writes (`writeMHLManifests`) can include it as
    /// `MHLCreatorInfo.operatorName` — `CopyEngineKit` has no direct access
    /// to `Offload`'s `AppSettings`, so the app passes this value in when it
    /// builds the engine's config. `nil`/empty omits the element, matching
    /// `MHLCreatorInfo`'s own default.
    public var operatorName: String?

    /// wah-copyd: receives `EngineEvent`s (job state changes, throttled
    /// progress, per-file outcomes). Called synchronously on whatever thread
    /// produced the event, so it must be cheap and thread-safe. `nil` (the
    /// default) emits nothing.
    public var eventSink: (@Sendable (EngineEvent) -> Void)?

    /// wah-copyd (M2): where copy/verify I/O buffers come from. The shared
    /// pool's budget bounds buffer memory across every engine in the process;
    /// tests may inject a small pool to observe the bound.
    public var bufferPool: BufferPool

    /// wah-copyd (M3): how many bytes are written between resume checkpoints
    /// (each one flushes the partial files and records the offset). Files
    /// smaller than this never checkpoint, so a stop still deletes their
    /// partials — they're cheap to redo. Default 256 MiB.
    public var checkpointInterval: Int64

    public init(
        chunkSize: Int = 8 * 1024 * 1024,
        maxConcurrentFiles: Int = 4,
        maxConcurrentJobs: Int = 3,
        syncPolicy: SyncPolicy = .perJob,
        syncOperations: @escaping @Sendable (Int32, SyncCall) -> Void = { fd, call in
            switch call {
            case .fsync: _ = fsync(fd)
            case .fullSync: _ = fcntl(fd, F_FULLFSYNC)
            }
        },
        allowSharedSourceParallelJobs: Bool = false,
        preVerifyHook: (@Sendable (URL) -> Void)? = nil,
        destinationWriteFailureHook: (@Sendable (URL) -> Bool)? = nil,
        volumeIdentityOverride: (@Sendable (String) -> String)? = nil,
        shouldStop: @escaping @Sendable () -> Bool = { false },
        onChunk: (@Sendable () -> Void)? = nil,
        preSourceReReadHook: (@Sendable (URL) -> Void)? = nil,
        operatorName: String? = nil,
        eventSink: (@Sendable (EngineEvent) -> Void)? = nil,
        bufferPool: BufferPool = .shared,
        checkpointInterval: Int64 = 256 << 20
    ) {
        self.chunkSize = chunkSize
        self.maxConcurrentFiles = maxConcurrentFiles
        self.maxConcurrentJobs = maxConcurrentJobs
        self.syncPolicy = syncPolicy
        self.syncOperations = syncOperations
        self.allowSharedSourceParallelJobs = allowSharedSourceParallelJobs
        self.preVerifyHook = preVerifyHook
        self.destinationWriteFailureHook = destinationWriteFailureHook
        self.volumeIdentityOverride = volumeIdentityOverride
        self.shouldStop = shouldStop
        self.onChunk = onChunk
        self.preSourceReReadHook = preSourceReReadHook
        self.operatorName = operatorName
        self.eventSink = eventSink
        self.bufferPool = bufferPool
        self.checkpointInterval = checkpointInterval
    }
}

/// V2-M7: the direction `CopyEngine.moveScheduledJob` moves a job within the
/// scheduled queue.
public enum MoveDirection: Sendable {
    case up
    case down
}

/// Errors thrown by `CopyEngine` itself (as opposed to per-file/per-task failures,
/// which are recorded in the database rather than thrown).
public enum CopyEngineError: Error, Sendable, Equatable {
    case jobNotFound(String)

    /// `resume(jobId:)` was called on a job that isn't currently `.paused`.
    case jobNotPaused(String)

    /// V2-M3: `createVerifyJob(assetId:...)` was given an asset id that
    /// doesn't exist.
    case assetNotFound(String)

    /// V2-M4: `createMHLVerifyJob(manifestURL:...)` was given a URL that
    /// doesn't exist, or exists but has no manifest this app can find
    /// (neither a `.mhl` file nor a folder containing/named `ascmhl`).
    case manifestNotFound(String)
}
