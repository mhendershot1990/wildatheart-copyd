import XCTest
import LibraryKit
@testable import CopyEngineKit

/// V2-M7 §6: `PlaybackURLResolver`'s pure URL-resolution logic — no real
/// files or media involved, just an injected `fileExists` closure standing
/// in for the filesystem.
final class PlaybackURLResolverTests: XCTestCase {
    private func instance(
        absolutePath: String,
        status: FileInstanceStatus = .verified
    ) -> FileInstanceRecord {
        FileInstanceRecord(
            id: UUID().uuidString, fileId: "file1", rootPath: "/Volumes/Dest",
            absolutePath: absolutePath, xxh64: "abc", status: status
        )
    }

    func testPrefersVerifiedInstanceThatExistsOnDisk() {
        let instances = [instance(absolutePath: "/Volumes/Dest/clip.mov")]
        let resolved = PlaybackURLResolver.resolve(
            instances: instances, originPath: "/Volumes/Card", relativePath: "clip.mov",
            fileExists: { $0 == "/Volumes/Dest/clip.mov" || $0 == "/Volumes/Card/clip.mov" }
        )
        XCTAssertEqual(resolved?.path, "/Volumes/Dest/clip.mov")
    }

    func testFallsBackToOriginPathWhenNoInstanceExists() {
        let instances = [instance(absolutePath: "/Volumes/Dest/clip.mov")]
        let resolved = PlaybackURLResolver.resolve(
            instances: instances, originPath: "/Volumes/Card", relativePath: "clip.mov",
            fileExists: { $0 == "/Volumes/Card/clip.mov" } // the destination copy is gone; only the source remains.
        )
        XCTAssertEqual(resolved?.path, "/Volumes/Card/clip.mov")
    }

    func testIgnoresUnverifiedInstanceEvenIfItsPathExists() {
        let instances = [instance(absolutePath: "/Volumes/Dest/clip.mov", status: .written)]
        let resolved = PlaybackURLResolver.resolve(
            instances: instances, originPath: "/Volumes/Card", relativePath: "clip.mov",
            fileExists: { _ in true } // both paths "exist", but the instance isn't verified.
        )
        XCTAssertEqual(resolved?.path, "/Volumes/Card/clip.mov", "an unverified instance must never be preferred")
    }

    func testReturnsNilWhenNeitherPathExists() {
        let instances = [instance(absolutePath: "/Volumes/Dest/clip.mov")]
        let resolved = PlaybackURLResolver.resolve(
            instances: instances, originPath: "/Volumes/Card", relativePath: "clip.mov",
            fileExists: { _ in false }
        )
        XCTAssertNil(resolved)
    }

    func testReturnsNilWithNoInstancesAndMissingOrigin() {
        let resolved = PlaybackURLResolver.resolve(
            instances: [], originPath: "/Volumes/Card", relativePath: "clip.mov",
            fileExists: { _ in false }
        )
        XCTAssertNil(resolved)
    }

    /// Multiple verified instances: the first one whose path exists on disk
    /// wins (a destination that's since been unmounted/deleted is skipped
    /// in favor of one that's still reachable).
    func testSkipsVerifiedInstanceThatNoLongerExistsInFavorOfOneThatDoes() {
        let instances = [
            instance(absolutePath: "/Volumes/DestGone/clip.mov"),
            instance(absolutePath: "/Volumes/DestStillHere/clip.mov"),
        ]
        let resolved = PlaybackURLResolver.resolve(
            instances: instances, originPath: "/Volumes/Card", relativePath: "clip.mov",
            fileExists: { $0 == "/Volumes/DestStillHere/clip.mov" }
        )
        XCTAssertEqual(resolved?.path, "/Volumes/DestStillHere/clip.mov")
    }
}
