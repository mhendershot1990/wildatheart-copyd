import Foundation

extension DispatchSemaphore {
    /// Waits without blocking a cooperative-pool thread. A plain `wait()` inside an async test
    /// holds one of the pool's (one-per-core) threads, which on a small CI runner can starve the
    /// engine the test is waiting for.
    func waitAsync() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.wait()
                continuation.resume()
            }
        }
    }
}
