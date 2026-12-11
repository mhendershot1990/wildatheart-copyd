import Foundation

/// Builds a fake camera card on disk for tests: nested directories, mixed file sizes
/// (including a 0-byte file), several few-MB files, and one ~40MB file — all with
/// deterministic (seeded, not random) content so hashes are stable across runs.
/// Also sprinkles in the junk `FileScanner` is supposed to skip.
///
/// Shared across CopyEngineKit test milestones — keep this stable.
enum FixtureCard {
    /// Relative paths of every *media* file the fixture writes (i.e. excluding the
    /// junk entries a correct scanner must skip), in the order they were created.
    struct Layout {
        let rootURL: URL
        let mediaRelativePaths: [String]
    }

    /// Creates a fresh fixture card under `parentDir` (a directory that must already
    /// exist) and returns its root URL plus the relative paths of its real media
    /// files.
    static func make(in parentDir: URL) throws -> Layout {
        let fm = FileManager.default
        let root = parentDir.appendingPathComponent("Card_\(UUID().uuidString)", isDirectory: true)
        let a001 = root.appendingPathComponent("A001", isDirectory: true)
        let clip = a001.appendingPathComponent("CLIP", isDirectory: true)
        try fm.createDirectory(at: clip, withIntermediateDirectories: true)

        var mediaRelativePaths: [String] = []

        // 0-byte file — must copy/verify/hash cleanly like any other file.
        let emptyURL = a001.appendingPathComponent("empty.mov")
        try Data().write(to: emptyURL)
        mediaRelativePaths.append("A001/empty.mov")

        // Several small-to-mid files (1, 2, 4, 8 MB), deterministic content.
        let sizesMB: [(index: Int, mb: Int)] = [(0, 1), (1, 2), (2, 4), (3, 8)]
        for (index, mb) in sizesMB {
            let url = clip.appendingPathComponent("clip\(index).mov")
            try deterministicData(seed: UInt64(index + 1), count: mb * 1024 * 1024).write(to: url)
            mediaRelativePaths.append("A001/CLIP/clip\(index).mov")
        }

        // One larger (~40MB) file.
        let bigURL = a001.appendingPathComponent("big.mov")
        try deterministicData(seed: 99, count: 40 * 1024 * 1024).write(to: bigURL)
        mediaRelativePaths.append("A001/big.mov")

        // A non-media sidecar file, for mediaKind coverage.
        let sidecarURL = a001.appendingPathComponent("notes.xml")
        try Data("<notes/>".utf8).write(to: sidecarURL)
        mediaRelativePaths.append("A001/notes.xml")

        // Junk a correct scanner must skip.
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(".DS_Store"))
        try Data([1, 2, 3]).write(to: a001.appendingPathComponent("._junk.mov"))
        let ascmhl = root.appendingPathComponent("ascmhl", isDirectory: true)
        try fm.createDirectory(at: ascmhl, withIntermediateDirectories: true)
        try Data("should be skipped entirely".utf8).write(to: ascmhl.appendingPathComponent("card.ascmhl"))

        return Layout(rootURL: root, mediaRelativePaths: mediaRelativePaths.sorted())
    }

    /// Deterministic seeded byte generator: byte[i] = f(seed, i). Not random — the
    /// same seed+count always produces the same bytes, so hashes are stable.
    static func deterministicData(seed: UInt64, count: Int) -> Data {
        // Byte i is the low byte of (i * 2654435761 + seed), which depends only on i mod 256,
        // so the content repeats every 256 bytes. Build one period and copy it: the same bytes as
        // computing each one, without ~2 s per MB of per-byte work in a debug build.
        let period = (0..<256).map { i in UInt8((UInt64(i) &* 2_654_435_761 &+ seed) & 0xFF) }
        var data = Data(capacity: count)
        var chunk = Data(period)
        while chunk.count < min(count, 1 << 20) { chunk.append(chunk) }
        while data.count + chunk.count <= count { data.append(chunk) }
        data.append(chunk.prefix(count - data.count))
        return data
    }
}
