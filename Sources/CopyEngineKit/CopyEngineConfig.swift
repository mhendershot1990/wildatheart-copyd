import Foundation

/// Tunables and test hooks for a `CopyEngine`.
public struct CopyEngineConfig: Sendable {
    /// Read/write chunk size for the streaming copy+hash loop.
    public var chunkSize: Int

    /// How many files a running job copies concurrently. A constant for v1;
    /// left configurable so M4's queue/throttling work has somewhere to plug in.
    public var maxConcurrentFiles: Int

    /// V2-M5: how many jobs `CopyEngine`'s driver may run at once, provided
    /// their volume sets (source + every destination) are pairwise disjoint
    /// with every other currently-running job's. Default `3`. `1` exactly
    /// reproduces v1/M4's strictly-serial queue.
    public var maxConcurrentJobs: Int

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

    public init(
        chunkSize: Int = 8 * 1024 * 1024,
        maxConcurrentFiles: Int = 2,
        maxConcurrentJobs: Int = 3,
        preVerifyHook: (@Sendable (URL) -> Void)? = nil,
        destinationWriteFailureHook: (@Sendable (URL) -> Bool)? = nil,
        volumeIdentityOverride: (@Sendable (String) -> String)? = nil,
        shouldStop: @escaping @Sendable () -> Bool = { false },
        onChunk: (@Sendable () -> Void)? = nil,
        preSourceReReadHook: (@Sendable (URL) -> Void)? = nil,
        operatorName: String? = nil
    ) {
        self.chunkSize = chunkSize
        self.maxConcurrentFiles = maxConcurrentFiles
        self.maxConcurrentJobs = maxConcurrentJobs
        self.preVerifyHook = preVerifyHook
        self.destinationWriteFailureHook = destinationWriteFailureHook
        self.volumeIdentityOverride = volumeIdentityOverride
        self.shouldStop = shouldStop
        self.onChunk = onChunk
        self.preSourceReReadHook = preSourceReReadHook
        self.operatorName = operatorName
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
