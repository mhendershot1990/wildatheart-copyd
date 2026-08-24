import Foundation

/// Tunables and test hooks for a `CopyEngine`.
public struct CopyEngineConfig: Sendable {
    /// Read/write chunk size for the streaming copy+hash loop.
    public var chunkSize: Int

    /// How many files a running job copies concurrently. A constant for v1;
    /// left configurable so M4's queue/throttling work has somewhere to plug in.
    public var maxConcurrentFiles: Int

    /// Test hook: called with each destination's final file URL after it has been
    /// renamed into place but before it is re-read for verification. Tests use this
    /// to corrupt a destination file and exercise the verify-failure path.
    public var preVerifyHook: (@Sendable (URL) -> Void)?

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

    public init(
        chunkSize: Int = 8 * 1024 * 1024,
        maxConcurrentFiles: Int = 2,
        preVerifyHook: (@Sendable (URL) -> Void)? = nil,
        shouldStop: @escaping @Sendable () -> Bool = { false },
        onChunk: (@Sendable () -> Void)? = nil,
        preSourceReReadHook: (@Sendable (URL) -> Void)? = nil
    ) {
        self.chunkSize = chunkSize
        self.maxConcurrentFiles = maxConcurrentFiles
        self.preVerifyHook = preVerifyHook
        self.shouldStop = shouldStop
        self.onChunk = onChunk
        self.preSourceReReadHook = preSourceReReadHook
    }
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
