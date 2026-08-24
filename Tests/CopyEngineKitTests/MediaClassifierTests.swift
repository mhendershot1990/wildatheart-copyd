import LibraryKit
import XCTest
@testable import CopyEngineKit

final class MediaClassifierTests: XCTestCase {
    func testFixedTableClassification() {
        // Video. `arx`/`ari` are deliberately excluded here — the
        // frame-capable override reclassifies them as `.image`; see
        // `testFrameCapableExtensionsOverrideToImage` below.
        for ext in ["r3d", "braw", "mxf", "mov", "crm", "R3D"] {
            XCTAssertEqual(MediaClassifier.mediaKind(forExtension: ext), .video, "\(ext) should classify as video")
        }

        // Image, including plain image extensions and the frame-capable
        // overrides (`arx`/`ari`/`dng`/`exr`).
        for ext in ["dng", "exr", "arx", "ari", "jpg", "DNG"] {
            XCTAssertEqual(MediaClassifier.mediaKind(forExtension: ext), .image, "\(ext) should classify as image")
        }

        // Audio.
        for ext in ["wav", "flac", "bwf"] {
            XCTAssertEqual(MediaClassifier.mediaKind(forExtension: ext), .audio, "\(ext) should classify as audio")
        }

        // Sidecar.
        for ext in ["rmd", "ale", "edl", "cdl", "drp"] {
            XCTAssertEqual(MediaClassifier.mediaKind(forExtension: ext), .sidecar, "\(ext) should classify as sidecar")
        }

        // Unrecognized -> nil, i.e. "fall back to UTType logic", which is
        // `FileScanner`'s job, not `MediaClassifier`'s.
        for ext in ["bin", "xyz123"] {
            XCTAssertNil(
                MediaClassifier.mediaKind(forExtension: ext),
                "\(ext) should not be recognized by the fixed table"
            )
        }
    }

    /// Deviation note (see `MediaClassifier`'s doc comment): the milestone
    /// spec's plain "video" extension list names `arx`/`ari`, but its very
    /// next sentence overrides those two specifically to `.image` — a single
    /// such file is one frame of a sequence, not a playable clip. This
    /// implementation follows that more specific override.
    func testFrameCapableExtensionsOverrideToImage() {
        XCTAssertEqual(MediaClassifier.mediaKind(forExtension: "arx"), .image)
        XCTAssertEqual(MediaClassifier.mediaKind(forExtension: "ari"), .image)
        XCTAssertEqual(MediaClassifier.mediaKind(forExtension: "ARX"), .image, "matching must be case-insensitive")
    }
}
