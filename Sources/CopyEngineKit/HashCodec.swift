import Foundation

/// Conversions between `HashAlgorithm` collections and the two on-disk string
/// forms `LibraryKit` records use: `copyJob.hashAlgos`' CSV, and
/// `copyTask.extraHashes`/`fileInstance.extraHashes`' JSON. Kept in
/// `CopyEngineKit` (rather than `LibraryKit`) since `HashAlgorithm` lives here.
enum HashAlgoCSV {
    /// Parses `copyJob.hashAlgos`. Unknown tokens are dropped rather than
    /// throwing (forward-compatible with a future algorithm this build
    /// doesn't know about). `.xxh64` is always included, even if the stored
    /// CSV somehow omitted it — it's the one algorithm that's never optional.
    static func parse(_ csv: String) -> [HashAlgorithm] {
        let parsed = csv.split(separator: ",").compactMap { HashAlgorithm(rawValue: String($0)) }
        return parsed.contains(.xxh64) ? parsed : [.xxh64] + parsed
    }

    /// Builds the CSV to persist on `copyJob.hashAlgos`: `.xxh64` first (added
    /// if the caller omitted it), then every other requested algorithm in the
    /// order given, deduplicated.
    static func join(_ algorithms: [HashAlgorithm]) -> String {
        let withXXH64 = algorithms.contains(.xxh64) ? algorithms : [.xxh64] + algorithms
        var seen = Set<HashAlgorithm>()
        let deduped = withXXH64.filter { seen.insert($0).inserted }
        return deduped.map(\.rawValue).joined(separator: ",")
    }
}

/// Encodes/decodes `copyTask.extraHashes`/`fileInstance.extraHashes`: a JSON
/// object of every *non*-`xxh64` algorithm computed, `HashAlgorithm.rawValue`
/// -> hex/id string. `xxh64` itself is never duplicated here — it already has
/// its own dedicated column on both tables.
///
/// `public` (V2-M4): the "Export MHL v1…" UI needs to rebuild a full
/// `[HashAlgorithm: String]` map from a task's `sourceXXH64` + `extraHashes`
/// columns from outside `CopyEngineKit`, and this is the one place that
/// already knows the JSON shape — simpler than duplicating it in `Offload`.
public enum ExtraHashesJSON {
    /// `nil` when `hashes` has nothing beyond (or in place of) `.xxh64` — the
    /// common case of a job that only computes the primary hash keeps this
    /// column `NULL` rather than persisting an empty `"{}"`.
    public static func encode(_ hashes: [HashAlgorithm: String]) -> String? {
        let extras = hashes.filter { $0.key != .xxh64 }
        guard !extras.isEmpty else { return nil }
        let dict = Dictionary(uniqueKeysWithValues: extras.map { ($0.key.rawValue, $0.value) })
        guard let data = try? JSONEncoder().encode(dict), let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }

    /// `[:]` for `nil`/unparseable input.
    public static func decode(_ json: String?) -> [HashAlgorithm: String] {
        guard let json, let data = json.data(using: .utf8) else { return [:] }
        guard let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        var result: [HashAlgorithm: String] = [:]
        for (key, value) in dict {
            if let algo = HashAlgorithm(rawValue: key) {
                result[algo] = value
            }
        }
        return result
    }
}
