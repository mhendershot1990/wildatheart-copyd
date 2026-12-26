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

    /// Regression (wah-copyd): a root given in its `/private/...` form (what
    /// e.g. a scratch dir under `/private/tmp` or `/private/var/folders`
    /// looks like once resolved) used to lose its first folder level from
    /// every relative path.
    func testPrivatePrefixedRootKeepsSubfolders() throws {
        let temp = try makeTempDir()
        let resolved = temp.resolvingSymlinksInPath().path   // e.g. /var/folders/...
        let privateRoot = URL(fileURLWithPath: resolved.hasPrefix("/private") ? resolved : "/private" + resolved)
        let clipDir = privateRoot.appendingPathComponent("A001_C001.RDC", isDirectory: true)
        try FileManager.default.createDirectory(at: clipDir, withIntermediateDirectories: true)
        try Data("r3d".utf8).write(to: clipDir.appendingPathComponent("A001_C001_001.R3D"))

        let files = try FileScanner.scan(root: privateRoot)
        XCTAssertEqual(files.map(\.relativePath), ["A001_C001.RDC/A001_C001_001.R3D"])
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

    /// A folder that can't be opened stops the scan and is named in the error.
    func testUnreadableFolderStopsTheScan() throws {
        let root = try makeTempDir()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.mov"))
        _ = try makeLockedFolder("CLIPS", in: root)

        XCTAssertThrowsError(try FileScanner.scan(root: root)) { error in
            let path = (error as? UnreadableFolderError)?.path ?? ""
            XCTAssertTrue(path.hasSuffix("/\(root.lastPathComponent)/CLIPS"), path)
        }
    }

    /// Mac drives always have these locked folders; they must not stop a scan.
    func testLockedMacSystemFoldersAreSkipped() throws {
        let root = try makeTempDir()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.mov"))
        _ = try makeLockedFolder(".DocumentRevisions-V100", in: root)
        _ = try makeLockedFolder(".TemporaryItems", in: root)

        XCTAssertEqual(try FileScanner.scan(root: root).map(\.relativePath), ["a.mov"])
    }

    private func makeLockedFolder(_ name: String, in root: URL) throws -> URL {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        addTeardownBlock { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        return folder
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

    // MARK: V2-M5 — FileFilter

    /// `filter: nil` (the default) must be byte-for-byte v1 behavior: a plain
    /// dotfile beyond the hard junk list is NOT skipped, matching
    /// `FileFilter.skipHidden`'s doc — that field only ever takes effect once
    /// a caller actually opts into a `FileFilter` in the first place.
    func testNilFilterIsUnchangedV1Behavior() throws {
        let root = try makeTempDir()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.mov"))
        try Data("x".utf8).write(to: root.appendingPathComponent(".hidden.mov"))

        let scanned = try FileScanner.scan(root: root)
        XCTAssertEqual(
            Set(scanned.map(\.relativePath)), ["a.mov", ".hidden.mov"],
            "filter: nil must not skip an ordinary dotfile beyond the hard junk list"
        )
    }

    func testExcludeGlobSkipsMatchingFiles() throws {
        let root = try makeTempDir()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.mov"))
        try Data("x".utf8).write(to: root.appendingPathComponent("b.tmp"))
        try Data("x".utf8).write(to: root.appendingPathComponent("c.tmp"))

        let scanned = try FileScanner.scan(root: root, filter: FileFilter(exclude: ["*.tmp"]))
        XCTAssertEqual(scanned.map(\.relativePath), ["a.mov"])
    }

    func testIncludeGlobLimitsToSubtree() throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        let a001 = root.appendingPathComponent("A001", isDirectory: true)
        let b002 = root.appendingPathComponent("B002", isDirectory: true)
        try fm.createDirectory(at: a001, withIntermediateDirectories: true)
        try fm.createDirectory(at: b002, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: a001.appendingPathComponent("clip.mov"))
        try Data("x".utf8).write(to: b002.appendingPathComponent("clip.mov"))

        let scanned = try FileScanner.scan(root: root, filter: FileFilter(include: ["A001/*"]))
        XCTAssertEqual(scanned.map(\.relativePath), ["A001/clip.mov"])
    }

    /// Exclude wins over include when a path happens to match both.
    func testExcludeWinsOverIncludeOnOverlap() throws {
        let root = try makeTempDir()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.mov"))
        try Data("x".utf8).write(to: root.appendingPathComponent("a.tmp"))

        let filter = FileFilter(include: ["a.*"], exclude: ["*.tmp"])
        let scanned = try FileScanner.scan(root: root, filter: filter)
        XCTAssertEqual(scanned.map(\.relativePath), ["a.mov"])
    }

    /// `skipHidden: true` additionally skips a plain dotfile beyond the hard
    /// junk list; `skipHidden: false` disables only that additional skip —
    /// the hard junk list itself (`.DS_Store` etc.) is never affected either
    /// way.
    func testSkipHiddenSemantics() throws {
        let root = try makeTempDir()
        try Data("x".utf8).write(to: root.appendingPathComponent("a.mov"))
        try Data("x".utf8).write(to: root.appendingPathComponent(".hidden.mov"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(".DS_Store"))

        let skipping = try FileScanner.scan(root: root, filter: FileFilter(skipHidden: true))
        XCTAssertEqual(
            skipping.map(\.relativePath), ["a.mov"],
            "skipHidden: true must additionally skip a plain dotfile"
        )

        let notSkipping = try FileScanner.scan(root: root, filter: FileFilter(skipHidden: false))
        XCTAssertEqual(
            Set(notSkipping.map(\.relativePath)), ["a.mov", ".hidden.mov"],
            "skipHidden: false must still never surface the hard junk list (.DS_Store)"
        )
    }
}
