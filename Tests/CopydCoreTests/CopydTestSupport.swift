import CopyEngineKit
import CopydCore
import Foundation
import XCTest

/// Captures every line the server writes, and lets a test wait for one.
final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [JSONObject] = []

    // Strong capture on purpose: work the server started (e.g. the metadata
    // probe after a job) may still write after the test body has returned.
    lazy var writer = LineWriter { line in
        let object = (try? JSONLine.decode(line)) ?? ["unparseable": line]
        self.lock.lock()
        self.lines.append(object)
        self.lock.unlock()
    }

    var all: [JSONObject] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func events(_ name: String) -> [JSONObject] {
        all.filter { $0["event"] as? String == name }
    }

    /// Polls (tests only) until a line matches, or fails after `timeout`.
    @discardableResult
    func waitFor(
        timeout: TimeInterval = 30,
        file: StaticString = #filePath, line: UInt = #line,
        _ predicate: (JSONObject) -> Bool
    ) async throws -> JSONObject {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let match = all.first(where: predicate) { return match }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for line; saw: \(all.map { JSONLine.encode($0) }.suffix(8))", file: file, line: line)
        throw CancellationError()
    }
}

/// A temp workspace: fake card, helper home, destinations.
struct CopydFixture {
    let root: URL
    var card: URL { root.appendingPathComponent("card", isDirectory: true) }
    var home: CopydHome { CopydHome(root: root.appendingPathComponent("home", isDirectory: true)) }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("copyd-\(UUID().uuidString)", isDirectory: true)
        let rdc = root.appendingPathComponent("card/A001_C001.RDC", isDirectory: true)
        try FileManager.default.createDirectory(at: rdc, withIntermediateDirectories: true)
        for index in 1...3 {
            try Data(repeating: UInt8(index), count: 200_000 + index)
                .write(to: rdc.appendingPathComponent("A001_C001_00\(index).R3D"))
        }
        try Data("sidecar".utf8).write(to: rdc.appendingPathComponent("A001_C001.RMD"))
    }

    func destination(_ name: String) -> String {
        root.appendingPathComponent(name, isDirectory: true).appendingPathComponent("A001").path
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

extension CopydServer {
    /// Sends one request and returns the response line.
    func request(
        _ collector: LineCollector, id: String, cmd: String, params: JSONObject = [:]
    ) async throws -> JSONObject {
        await handle(line: JSONLine.encode(["id": id, "cmd": cmd, "params": params]))
        return try await collector.waitFor { $0["id"] as? String == id }
    }
}

extension Dictionary where Key == String, Value == Any {
    var result: JSONObject { self["result"] as? JSONObject ?? [:] }
    var ok: Bool { self["ok"] as? Bool ?? false }
}
