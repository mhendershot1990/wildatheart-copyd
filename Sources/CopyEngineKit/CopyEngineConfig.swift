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

    /// M4 hook: consulted between chunks so a future pause/cancel can interrupt an
    /// in-progress copy cooperatively. Always returns `false` ("keep going") in M3 —
    /// pause/resume/cancel is out of scope for this milestone.
    public var shouldStop: @Sendable () -> Bool

    public init(
        chunkSize: Int = 8 * 1024 * 1024,
        maxConcurrentFiles: Int = 2,
        preVerifyHook: (@Sendable (URL) -> Void)? = nil,
        shouldStop: @escaping @Sendable () -> Bool = { false }
    ) {
        self.chunkSize = chunkSize
        self.maxConcurrentFiles = maxConcurrentFiles
        self.preVerifyHook = preVerifyHook
        self.shouldStop = shouldStop
    }
}

/// Errors thrown by `CopyEngine` itself (as opposed to per-file/per-task failures,
/// which are recorded in the database rather than thrown).
public enum CopyEngineError: Error, Sendable, Equatable {
    case jobNotFound(String)
}
