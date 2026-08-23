import Foundation

/// A minimal fixture for M4's pause/resume/cancel/crash-recovery/serial-queue tests,
/// where the point of each test is coordinating with `CopyEngineConfig.onChunk` — not
/// moving real bytes. `FixtureCard` (several MB to ~40MB, times two destinations) is
/// overkill for these and would multiply this suite's runtime; every file here is
/// smaller than any `chunkSize` these tests use, so each file is exactly one chunk in
/// the copy loop and one chunk per destination in the verify loop — which is what
/// lets those tests count `onChunk` calls to land a pause/cancel deterministically.
enum SmallFixture {
    struct Layout {
        let rootURL: URL
        let mediaRelativePaths: [String]
    }

    /// Creates `fileCount` small, distinctly-sized files (tens of KB) directly under
    /// a fresh directory under `parentDir`.
    static func make(in parentDir: URL, fileCount: Int = 3) throws -> Layout {
        let fm = FileManager.default
        let root = parentDir.appendingPathComponent("SmallCard_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        var paths: [String] = []
        for index in 0..<fileCount {
            let name = "clip\(index).mov"
            let sizeBytes = (40 + index * 20) * 1024 // 40KB, 60KB, 80KB, ... — all sub-chunk-size.
            let url = root.appendingPathComponent(name)
            try FixtureCard.deterministicData(seed: UInt64(index + 1), count: sizeBytes).write(to: url)
            paths.append(name)
        }

        return Layout(rootURL: root, mediaRelativePaths: paths.sorted())
    }

    /// Creates a single file of `sizeBytes` directly under a fresh directory under
    /// `parentDir` — for tests that just need one file to copy (e.g. the serial-queue
    /// test), where the specific size doesn't matter beyond "at least one chunk".
    static func makeSingleFile(in parentDir: URL, sizeBytes: Int = 32 * 1024) throws -> Layout {
        let fm = FileManager.default
        let root = parentDir.appendingPathComponent("SmallCard_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let name = "clip0.mov"
        try FixtureCard.deterministicData(seed: 1, count: sizeBytes).write(to: root.appendingPathComponent(name))

        return Layout(rootURL: root, mediaRelativePaths: [name])
    }
}
