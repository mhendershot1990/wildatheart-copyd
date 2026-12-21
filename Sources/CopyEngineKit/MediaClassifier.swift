import LibraryKit

/// A fixed, lowercase-extension classification table for pro camera/production
/// formats, consulted by `FileScanner` BEFORE its `UTType`-based fallback.
///
/// Deviation/note (simplest option on an internal contradiction in the V2-M1
/// spec): the spec's plain "video" bucket list includes `ari` and `arx`, but
/// its very next sentence says frame-capable extensions — explicitly naming
/// `arx` and `ari` alongside `dng`/`exr`/`dpx`/`tif` — "stay mediaKind image
/// at file level; the clip model conveys sequence-ness." Those two sentences
/// disagree for exactly `ari`/`arx`. This implementation follows the more
/// specific, more detailed rule (the frame-capable override) since it's the
/// one that actually explains *why* — a single `.arx`/`.ari` file is one
/// frame of an ARRIRAW sequence, not a playable video container — and because
/// it's a prerequisite for `ClipDetector`'s ARRIRAW anchor case to make sense
/// at the file level. `frameCapableExtensions` is checked first, ahead of the
/// plain `videoExtensions` table, to realize that override.
public enum MediaClassifier {
    /// Video container/camera-raw extensions. (`ari`/`arx` are overridden to
    /// `.image` by `frameCapableExtensions` below — see the type's doc.)
    private static let videoExtensions: Set<String> = [
        "r3d", "braw", "ari", "arx", "crm", "cine", "mxf", "mov", "mp4", "m4v",
        "mts", "m2ts", "avi", "mpg", "insv", "360",
    ]

    private static let imageExtensions: Set<String> = [
        "dng", "exr", "dpx", "tif", "tiff", "jpg", "jpeg", "png", "heic", "cr3", "arw", "nef", "raf",
    ]

    private static let audioExtensions: Set<String> = [
        "wav", "bwf", "aif", "aiff", "mp3", "flac", "m4a",
    ]

    private static let sidecarExtensions: Set<String> = [
        "xml", "ale", "edl", "cdl", "cube", "look", "lut", "rmd", "sidecar", "drp", "json", "txt", "pdf",
    ]

    /// Extensions whose files are individual frames of an image sequence
    /// (ARRIRAW `.arx`/`.ari` included) rather than a self-contained playable
    /// clip. Classified `.image` at the file level — `ClipDetector`'s clip
    /// model is what conveys "this is actually a sequence."
    ///
    /// Deliberately separate from `ClipDetector`'s per-job frame list (the
    /// server's editable `frame` list): this only picks a file's display
    /// kind and is never matched against the server, so it stays fixed.
    public static let frameCapableExtensions: Set<String> = ["arx", "ari", "dng", "exr", "dpx", "tif"]

    /// Classifies a lowercase (or mixed-case — this lowercases internally)
    /// file extension using the fixed pro-format table. Returns `nil` for an
    /// extension the table doesn't recognize, which is `FileScanner`'s signal
    /// to fall back to its existing `UTType`-based classification.
    public static func mediaKind(forExtension ext: String) -> MediaKind? {
        let lower = ext.lowercased()
        if frameCapableExtensions.contains(lower) {
            return .image
        }
        if videoExtensions.contains(lower) {
            return .video
        }
        if imageExtensions.contains(lower) {
            return .image
        }
        if audioExtensions.contains(lower) {
            return .audio
        }
        if sidecarExtensions.contains(lower) {
            return .sidecar
        }
        return nil
    }
}
