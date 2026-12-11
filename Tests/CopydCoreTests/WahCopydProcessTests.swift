import CopydCore
import Foundation
import XCTest

/// Drives the real `wah-copyd` binary over its stdin/stdout pipes — the
/// exact path the Electron launcher uses.
final class WahCopydProcessTests: XCTestCase {
    private var binaryURL: URL {
        // The .xctest bundle sits next to the built products.
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        return products.appendingPathComponent("wah-copyd")
    }

    func testBinaryOffloadsOverPipesAndShutsDownOnEOF() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binaryURL.path), "wah-copyd not built")
        let fixture = try CopydFixture()
        defer { fixture.cleanup() }

        let process = Process()
        process.executableURL = binaryURL
        process.arguments = ["--home", fixture.home.root.path, "--no-volume-watch"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()

        let reader = LineReader(handle: output.fileHandleForReading)
        func send(_ object: JSONObject) {
            input.fileHandleForWriting.write(Data((JSONLine.encode(object) + "\n").utf8))
        }

        let ready = try reader.next { $0["event"] as? String == "ready" }
        XCTAssertEqual(ready["protocol"] as? String, "wah-copyd/1")

        send(["id": 1, "cmd": "startJob", "params": [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001",
        ]])
        let response = try reader.next { ($0["id"] as? Int) == 1 }
        XCTAssertEqual(response["ok"] as? Bool, true)
        let completed = try reader.next { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(completed["state"] as? String, "completed")

        try input.fileHandleForWriting.close()  // launcher went away
        let shutdown = try reader.next { $0["event"] as? String == "shutdown" }
        XCTAssertEqual(shutdown["reason"] as? String, "stdin closed")
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}

/// Blocking line reader over a pipe, with a timeout per wait.
private final class LineReader {
    private let handle: FileHandle
    private var buffer = Data()

    init(handle: FileHandle) {
        self.handle = handle
    }

    func next(timeout: TimeInterval = 30, _ predicate: (JSONObject) -> Bool) throws -> JSONObject {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                let object = try JSONLine.decode(String(decoding: lineData, as: UTF8.self))
                if predicate(object) { return object }
            }
            let chunk = handle.availableData
            if chunk.isEmpty { break }  // EOF
            buffer.append(chunk)
        }
        throw CopydError.failed("no matching line before timeout/EOF")
    }
}
