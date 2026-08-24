import Foundation

/// V2-M7: renders a `PresetRecord.labelTemplate`/`subfolderTemplate` string's
/// `{date}`/`{label}`/`{reel}`/`{volume}` tokens into a concrete string —
/// `NewOffloadSheet` uses this both for the new job's label (from a preset's
/// `labelTemplate`) and for the relative subfolder appended to every chosen
/// destination (from `subfolderTemplate`).
///
/// Lives in `CopyEngineKit` rather than `LibraryKit` (deviation/design note,
/// per the milestone's "note the choice"): it's pure string logic with no
/// database involvement — `PresetRecord` merely stores the template text as
/// opaque `TEXT`, the same "owning module renders/parses, `LibraryKit` just
/// stores the string" convention `HashAlgoCSV`/`FileFilterJSON` already use —
/// and `CopyEngineKit` is where `Offload`'s `NewOffloadSheet` already reaches
/// for every other job-construction helper (`HashAlgorithm`, `FileFilter`,
/// `CardDetector`).
public enum TemplateRenderer {
    /// The values a template's recognized tokens substitute in as. Any of
    /// `label`/`reel`/`volume` being `nil` (e.g. `reel` when the source isn't
    /// a recognized camera card) renders that token as `""`, per the
    /// milestone spec — not an error, and not a reason to leave the token
    /// text in place.
    public struct Values: Sendable {
        public var date: Date
        public var label: String?
        public var reel: String?
        public var volume: String?

        public init(date: Date = Date(), label: String? = nil, reel: String? = nil, volume: String? = nil) {
            self.date = date
            self.label = label
            self.reel = reel
            self.volume = volume
        }
    }

    private static let dateFormat = "yyyy-MM-dd"

    /// Substitutes every recognized token (`{date}`, `{label}`, `{reel}`,
    /// `{volume}`) in `template` with its value from `values`, then cleans
    /// up any `/`-separator artifact an empty substitution left behind
    /// (a doubled `//`, or a leading/trailing `/`) — see
    /// `collapseSeparators`. Any OTHER `{...}`-shaped (or plain) text in
    /// `template` is left exactly as written; this never treats an unknown
    /// token as an error.
    public static func render(_ template: String, values: Values) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = dateFormat

        var result = template
        result = result.replacingOccurrences(of: "{date}", with: formatter.string(from: values.date))
        result = result.replacingOccurrences(of: "{label}", with: values.label ?? "")
        result = result.replacingOccurrences(of: "{reel}", with: values.reel ?? "")
        result = result.replacingOccurrences(of: "{volume}", with: values.volume ?? "")
        return collapseSeparators(result)
    }

    /// Collapses any run of consecutive `/` (left behind when a token in the
    /// middle of a path-shaped template rendered empty) down to a single
    /// `/`, then trims a leading/trailing `/` (left behind when the FIRST or
    /// LAST token rendered empty) — e.g. `"{reel}/{label}"` with no `reel`
    /// renders as `"label"`, not `"/label"`.
    private static func collapseSeparators(_ text: String) -> String {
        var collapsed = ""
        var lastWasSlash = false
        for character in text {
            if character == "/" {
                if lastWasSlash { continue }
                lastWasSlash = true
            } else {
                lastWasSlash = false
            }
            collapsed.append(character)
        }
        while collapsed.hasPrefix("/") { collapsed.removeFirst() }
        while collapsed.hasSuffix("/") { collapsed.removeLast() }
        return collapsed
    }
}
