import Foundation

/// Durable outbox for events the wildatheart server must receive.
///
/// The helper writes each server-bound event here *itself* (rather than
/// relying on the launcher to forward it from stdout), so an event survives
/// the launcher crashing or quitting. The launcher's spool sender POSTs every
/// file to `/hooks/transfer/events` oldest-first and deletes it on a 2xx; the
/// server dedupes on `spool_id`.
///
/// Each file is written atomically (temp file + rename) and named
/// `<epoch-ms>-<spool_id>.json` so a plain lexical sort is chronological.
public final class EventSpool: @unchecked Sendable {
    public let directory: URL
    private let source: String
    private let lock = NSLock()
    private var lastMillis: Int64 = 0

    public init(directory: URL, source: String = "wah-copyd/\(CopydVersion.current)") {
        self.directory = directory
        self.source = source
    }

    /// Writes one event and returns its `spool_id`. Failures are reported
    /// to the caller (the server would otherwise silently miss an event).
    @discardableResult
    public func append(type: String, payload: JSONObject, occurredAt: Date = Date()) throws -> String {
        let spoolId = UUID().uuidString.lowercased()
        let envelope: JSONObject = [
            "spool_id": spoolId,
            "type": type,
            "occurred_at": JSONLine.timestamp(occurredAt),
            "source": source,
            "payload": payload,
        ]
        let millis = nextMillis(for: occurredAt)
        let name = String(format: "%013lld-%@.json", millis, spoolId)
        let final = directory.appendingPathComponent(name)
        let temp = directory.appendingPathComponent(".\(name).tmp")
        try Data(JSONLine.encode(envelope).utf8).write(to: temp)
        _ = try FileManager.default.replaceItemAt(final, withItemAt: temp)
        return spoolId
    }

    /// Strictly increasing per process, so two events in the same millisecond
    /// still sort in the order they were appended.
    private func nextMillis(for date: Date) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let millis = max(Int64(date.timeIntervalSince1970 * 1000), lastMillis + 1)
        lastMillis = millis
        return millis
    }

    /// Spool files currently waiting, oldest first (used by tests and `status`).
    public func pending() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted()
            .map { directory.appendingPathComponent($0) }
    }
}

public enum CopydVersion {
    public static let current = "0.2.0"
    public static let protocolVersion = "wah-copyd/1"
    public static let transferLogSchema = "wah-transfer-log/1"
    public static let manifestSchema = "wah-manifest/1"
    public static let clipsSchema = "wah-clips/1"
    public static let metadataSchema = "wah-metadata/1"
}
