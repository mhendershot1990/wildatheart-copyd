import Foundation

/// Computes a smoothed transfer rate (bytes/sec) and ETA per job from
/// successive observed `bytesDone` samples.
///
/// Per the milestone note: the database persists `bytesDone` at most ~1Hz
/// (see `ProgressTracker`), which is enough resolution for v1 — rather than
/// adding a new engine callback purely for the UI, this derives MB/s and ETA
/// entirely from the `bytesDone` deltas the Transfer view already observes
/// via `observeActiveJobs()`. Simple exponential smoothing avoids a jumpy
/// display across successive ~1s samples; the first sample for a job (no
/// prior point to diff against) and any non-positive elapsed/byte delta show
/// "—" rather than a rate, per the spec.
@MainActor
final class TransferRateEstimator {
    private struct Sample {
        let date: Date
        let bytesDone: Int64
    }

    /// Smoothing factor for the exponential moving average — higher weighs
    /// recent samples more heavily. Chosen to settle within a few seconds
    /// without being too jumpy; not spec-mandated, simplest reasonable pick.
    private let alpha = 0.35

    private var lastSample: [String: Sample] = [:]
    private var smoothedBytesPerSecond: [String: Double] = [:]

    /// Feeds a newly-observed `bytesDone` for `jobId`. Call once per job on
    /// every `observeActiveJobs()` update.
    func observe(jobId: String, bytesDone: Int64, at date: Date = Date()) {
        defer { lastSample[jobId] = Sample(date: date, bytesDone: bytesDone) }

        guard let previous = lastSample[jobId] else { return }
        let elapsed = date.timeIntervalSince(previous.date)
        let deltaBytes = bytesDone - previous.bytesDone
        // A resumed/re-run job can restart lower than its last-seen sample —
        // treat that as "no data yet" rather than a negative rate.
        guard elapsed > 0.05, deltaBytes >= 0 else { return }

        let instantaneous = Double(deltaBytes) / elapsed
        if let existing = smoothedBytesPerSecond[jobId] {
            smoothedBytesPerSecond[jobId] = existing * (1 - alpha) + instantaneous * alpha
        } else {
            smoothedBytesPerSecond[jobId] = instantaneous
        }
    }

    /// Drops all state for a job — call when it leaves the active list (it
    /// finished, or the selection moved on) so a later re-run starts fresh.
    func reset(jobId: String) {
        lastSample[jobId] = nil
        smoothedBytesPerSecond[jobId] = nil
    }

    /// "12.3 MB/s", or "—" until a smoothed rate is available.
    func rateString(jobId: String) -> String {
        guard let rate = smoothedBytesPerSecond[jobId], rate > 0 else { return "—" }
        return String(format: "%.1f MB/s", rate / 1_000_000)
    }

    /// "1:23:04"-style ETA for `bytesRemaining` at the job's current smoothed
    /// rate, or "—" until a rate is available.
    func etaString(jobId: String, bytesRemaining: Int64) -> String {
        guard let rate = smoothedBytesPerSecond[jobId], rate > 0 else { return "—" }
        guard bytesRemaining > 0 else { return "0:00" }
        return Formatting.duration(Double(bytesRemaining) / rate)
    }
}
