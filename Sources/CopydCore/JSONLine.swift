import Foundation

/// The wire protocol is newline-delimited JSON: one object per line in each
/// direction. Objects are plain `[String: Any]` dictionaries built from
/// JSON-compatible values (String, Int, Int64, Double, Bool, NSNull, arrays,
/// nested dictionaries) — simpler than a Codable type per message for a
/// protocol with many small, heterogeneous messages.
public typealias JSONObject = [String: Any]

public enum JSONLine {
    /// Serializes `object` as a single line (no trailing newline). Keys are
    /// sorted so output is deterministic (golden-transcript tests rely on it).
    ///
    /// Wrapped in `autoreleasepool`: `JSONSerialization` returns autoreleased
    /// Foundation objects, and callers run on background threads whose pools
    /// aren't drained per call — writing a 250k-line transfer log otherwise
    /// held ~1.2 GB of them until the write finished.
    public static func encode(_ object: JSONObject) -> String {
        autoreleasepool { encodeUnpooled(object) }
    }

    private static func encodeUnpooled(_ object: JSONObject) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let line = String(data: data, encoding: .utf8)
        else {
            return #"{"event":"internalError","message":"unencodable message"}"#
        }
        return line
    }

    public static func decode(_ line: String) throws -> JSONObject {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject
        else {
            throw CopydError.badRequest("each line must be a JSON object")
        }
        return object
    }

    /// ISO-8601 with fractional seconds, UTC — the format every timestamp on
    /// the wire (and in transfer logs / spool files) uses.
    public static func timestamp(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

/// Thread-safe sink for outgoing lines. Responses (from command handlers on
/// arbitrary tasks) and events (from engine threads) share one stream, so
/// every write is serialized under a lock and written whole.
public final class LineWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let write: (String) -> Void

    public init(write: @escaping (String) -> Void) {
        self.write = write
    }

    /// Writes to a file handle (stdout in production), one `\n`-terminated line per call.
    public static func fileHandle(_ handle: FileHandle) -> LineWriter {
        LineWriter { line in
            handle.write(Data((line + "\n").utf8))
        }
    }

    public func send(_ object: JSONObject) {
        let line = JSONLine.encode(object)
        lock.lock()
        defer { lock.unlock() }
        write(line)
    }
}

/// Errors returned to the client as `{"ok": false, "error": {"code", "message"}}`.
public enum CopydError: Error, Equatable {
    case badRequest(String)
    case unknownCommand(String)
    case notFound(String)
    case invalidState(String)
    case failed(String)

    public var code: String {
        switch self {
        case .badRequest: "bad_request"
        case .unknownCommand: "unknown_command"
        case .notFound: "not_found"
        case .invalidState: "invalid_state"
        case .failed: "failed"
        }
    }

    public var message: String {
        switch self {
        case let .badRequest(m), let .unknownCommand(m), let .notFound(m), let .invalidState(m), let .failed(m): m
        }
    }
}

/// Typed accessors over a request's `params` object.
public struct Params {
    public let raw: JSONObject

    public init(_ raw: JSONObject) {
        self.raw = raw
    }

    public func string(_ key: String) throws -> String {
        guard let value = raw[key] as? String, !value.isEmpty else {
            throw CopydError.badRequest("missing string param '\(key)'")
        }
        return value
    }

    public func optionalString(_ key: String) -> String? {
        raw[key] as? String
    }

    public func strings(_ key: String) throws -> [String] {
        guard let value = raw[key] as? [String] else {
            throw CopydError.badRequest("missing string-array param '\(key)'")
        }
        return value
    }

    public func optionalStrings(_ key: String) -> [String]? {
        raw[key] as? [String]
    }

    public func int(_ key: String, default fallback: Int) -> Int {
        (raw[key] as? NSNumber)?.intValue ?? fallback
    }

    public func bool(_ key: String, default fallback: Bool) -> Bool {
        (raw[key] as? Bool) ?? fallback
    }

    public func object(_ key: String) -> JSONObject? {
        raw[key] as? JSONObject
    }

    /// Parses a string param into a `RawRepresentable` enum, with a default
    /// when absent and a clear error when present but unknown.
    public func enumValue<E: RawRepresentable>(_ key: String, default fallback: E) throws -> E where E.RawValue == String {
        guard let rawValue = raw[key] as? String else { return fallback }
        guard let value = E(rawValue: rawValue) else {
            throw CopydError.badRequest("invalid value '\(rawValue)' for '\(key)'")
        }
        return value
    }
}
