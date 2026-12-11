import Foundation

/// Runs blocking file work (read, write, hash, fsync, verify) off Swift's cooperative thread pool.
///
/// The cooperative pool has one thread per core. Per-file copy work blocks for as long as the
/// disks take, so running it directly in `TaskGroup` children can occupy every pool thread: then
/// nothing else async makes progress (the engine actor, `pause`/`cancel`, wah-copyd's `status`
/// replies and event lines) until a file finishes. On a 3-core CI runner that was a deadlock.
/// A concurrent GCD queue grows threads for blocked work instead. Concurrency stays bounded by the
/// callers (`maxConcurrentFiles` per job), not by this queue.
enum BlockingIO {
    private static let queue = DispatchQueue(
        label: "wah.copy-engine.blocking-io",
        qos: .utility,
        attributes: .concurrent
    )

    /// Runs `work` on the blocking-I/O queue and resumes the caller when it returns.
    static func run(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                work()
                continuation.resume()
            }
        }
    }
}
