import XCTest
import LibraryKit
@testable import CopyEngineKit

final class FileScannerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testScannerSkipsJunkAndOrdersDeterministically() throws {
        let root = try makeTempDir()
        let fm = FileManager.default

        // Real media, deliberately created out of sorted order.
        try Data("b content".utf8).write(to: root.appendingPathComponent("b.mov"))
        try Data("a content".utf8).write(to: root.appendingPathComponent("a.mov"))
        let subdir = root.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: subdir, withIntermediateDirectories: true)
        try Data("c content".utf8).write(to: subdir.appendingPathComponent("c.mov"))

        // Junk that must be skipped.
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(".DS_Store"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("._a.mov"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(".Spotlight-V100"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(".fseventsd"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(".Trashes"))
        let ascmhl = root.appendingPathComponent("ascmhl", isDirectory: true)
        try fm.createDirectory(at: ascmhl, withIntermediateDirectories: true)
        try Data("manifest".utf8).write(to: ascmhl.appendingPathComponent("card.ascmhl"))

        let scanned = try FileScanner.scan(root: root)

        XCTAssertEqual(scanned.map(\.relativePath), ["a.mov", "b.mov", "sub/c.mov"], "junk must be skipped, order must be deterministic")
    }

    func testMediaKindClassification() throws {
        let root = try makeTempDir()
        let names = ["clip.mov", "photo.jpg", "sound.wav", "notes.xml", "misc.bin"]
        for name in names {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }

        let scanned = try FileScanner.scan(root: root)
        let kindByName = Dictionary(uniqueKeysWithValues: scanned.map { ($0.fileName, $0.mediaKind) })

        XCTAssertEqual(kindByName["clip.mov"], .video)
        XCTAssertEqual(kindByName["photo.jpg"], .image)
        XCTAssertEqual(kindByName["sound.wav"], .audio)
        XCTAssertEqual(kindByName["notes.xml"], .sidecar)
        XCTAssertEqual(kindByName["misc.bin"], .other)
    }
}
