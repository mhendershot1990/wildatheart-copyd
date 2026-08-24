import Foundation
import LibraryKit

/// V2-M7 §6: resolves which on-disk URL, if any, `FileDetailPane` should
/// attempt inline playback of for a single selected video file.
///
/// Factored out as a pure function (existence checks injected as a closure)
/// so it's unit-testable without any real media, `AVFoundation`, or even a
/// real filesystem — the only real caller, `FileDetailPane`, lives in the
/// `Offload` executable target, which has no test target of its own; this
/// lives in `CopyEngineKit` (a library target `CopyEngineKitTests` already
/// exercises) purely so the logic itself can be tested directly. Design note
/// per the milestone: no other module reaches into `CopyEngineKit` for
/// view-layer helpers before this, but the alternative — leaving this
/// untested, or standing up a whole new `OffloadTests` target just for one
/// pure function — is more machinery for less benefit.
public enum PlaybackURLResolver {
    /// Prefers a VERIFIED `FileInstanceRecord` whose `absolutePath` exists on
    /// disk right now; falls back to `originPath` + `relativePath` (the
    /// asset's original source location) if THAT exists; `nil` if neither
    /// does. `instances` needs no pre-filtering by the caller — only
    /// `.verified` ones are ever considered, and `fileExists` is asked about
    /// nothing else than the two candidate paths this considers.
    public static func resolve(
        instances: [FileInstanceRecord],
        originPath: String,
        relativePath: String,
        fileExists: (String) -> Bool
    ) -> URL? {
        if let instance = instances.first(where: { $0.status == .verified && fileExists($0.absolutePath) }) {
            return URL(fileURLWithPath: instance.absolutePath)
        }

        let originCandidate = URL(fileURLWithPath: originPath).appendingPathComponent(relativePath).path
        if fileExists(originCandidate) {
            return URL(fileURLWithPath: originCandidate)
        }

        return nil
    }
}
