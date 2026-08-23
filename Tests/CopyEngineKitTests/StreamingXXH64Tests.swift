import XCTest
@testable import CopyEngineKit
import Foundation

/// Reference digests below were derived mechanically at dev time by compiling
/// a tiny C program against the vendored `xxhash.c` (v0.8.3) and printing the
/// XXH64 (seed 0) digests for each input — not recalled from memory. See the
/// milestone report for the exact harness used.
final class StreamingXXH64Tests: XCTestCase {

    /// Deterministic 10KB byte pattern: byte i = (i * 37 + 11) % 256.
    private func tenKBPattern() -> Data {
        var bytes = [UInt8](repeating: 0, count: 10240)
        for i in 0..<10240 {
            bytes[i] = UInt8((i * 37 + 11) % 256)
        }
        return Data(bytes)
    }

    func testEmptyInput() {
        let hasher = StreamingXXH64()
        XCTAssertEqual(hasher.finalize(), 0xEF46DB3751D8E999)
        XCTAssertEqual(hasher.hexDigest, "ef46db3751d8e999")
    }

    func testSingleByteA() {
        let hasher = StreamingXXH64()
        hasher.update(Data("a".utf8))
        XCTAssertEqual(hasher.finalize(), 0xD24EC4F1A98C6E5B)
    }

    func testAbc() {
        let hasher = StreamingXXH64()
        hasher.update(Data("abc".utf8))
        XCTAssertEqual(hasher.finalize(), 0x44BC2CF5AD770999)
    }

    func testTenKBPattern() {
        let hasher = StreamingXXH64()
        hasher.update(tenKBPattern())
        XCTAssertEqual(hasher.finalize(), 0x437DC75284FE7487)
    }

    func testChunkedUpdateMatchesSingleShotForAbc() {
        let oneShot = StreamingXXH64()
        oneShot.update(Data("abc".utf8))

        let chunked = StreamingXXH64()
        chunked.update(Data("a".utf8))
        chunked.update(Data("b".utf8))
        chunked.update(Data("c".utf8))

        XCTAssertEqual(chunked.finalize(), oneShot.finalize())
        XCTAssertEqual(chunked.finalize(), 0x44BC2CF5AD770999)
    }

    func testChunkedUpdateMatchesSingleShotForTenKBPattern() {
        let data = tenKBPattern()

        let oneShot = StreamingXXH64()
        oneShot.update(data)

        // Feed the same bytes in three uneven chunks (4096, 3000, 3144 bytes).
        let chunked = StreamingXXH64()
        chunked.update(data.subdata(in: 0..<4096))
        chunked.update(data.subdata(in: 4096..<7096))
        chunked.update(data.subdata(in: 7096..<data.count))

        XCTAssertEqual(chunked.finalize(), oneShot.finalize())
        XCTAssertEqual(chunked.finalize(), 0x437DC75284FE7487)
    }
}
