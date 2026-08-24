import XCTest
import GRDB
@testable import CopyEngineKit
import LibraryKit

/// Throughput benchmark against real ARRIRAW frames. Skipped unless
/// OFFLOAD_BENCH=1 (writes ~1 GB per run) and the footage is present.
final class OffloadBenchmarkTests: XCTestCase {
    func testOffloadThroughputOneRealClip() async throws {
        guard ProcessInfo.processInfo.environment["OFFLOAD_BENCH"] == "1" else {
            throw XCTSkip("set OFFLOAD_BENCH=1 to run")
        }
        let clip = URL(fileURLWithPath:
            "/Users/marshallhendershot/Desktop/test_footage/jeep/20250114_day001/ocn/C001R25P/C001R25P/C001C001_250110_R25P")
        guard FileManager.default.fileExists(atPath: clip.path) else {
            throw XCTSkip("footage not present")
        }

        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("offload-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let destA = temp.appendingPathComponent("destA")
        let destB = temp.appendingPathComponent("destB")
        try FileManager.default.createDirectory(at: destA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destB, withIntermediateDirectories: true)
        let bundle = try LibraryBundle.create(at: temp.appendingPathComponent("Bench.offloadlib"))
        let engine = CopyEngine(bundle: bundle)

        let start = Date()
        let jobId = try await engine.createJob(
            source: clip, destinations: [destA, destB],
            label: "bench", targetFolderId: "root", mode: .offload)
        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)
        let seconds = Date().timeIntervalSince(start)

        let (state, bytes) = try await bundle.dbPool.read { db in
            let job = try CopyJobRecord.fetchOne(db, key: jobId)
            return (job?.state, job?.bytesTotal ?? 0)
        }
        XCTAssertEqual(state, .completed)
        let mb = Double(bytes) / 1_048_576
        print(String(format: "BENCH: offload %.0f MB (74 files) to 2 destinations in %.1fs = %.0f MB/s effective (copy+verify)", mb, seconds, mb / seconds))
    }
}
