import XCTest
@testable import CopyEngineKit
import Foundation

/// V2-M3 HashKit: vectors for every algorithm, plus `MultiHasher`
/// chunked-vs-one-shot equivalence.
///
/// Vector provenance (every vector below was mechanically derived or
/// cross-checked at dev time — none recalled from memory):
///
/// - MD5/SHA-1/SHA-256 empty-string and `"abc"` vectors are the canonical,
///   widely-published NIST/RFC test vectors, cross-checked in this sandbox
///   via `echo -n "" | md5`/`shasum -a 1`/`shasum -a 256` (and the same for
///   `"abc"`), e.g.:
///   `echo -n "abc" | md5`       -> 900150983cd24fb0d6963f7d28e17f72
///   `echo -n "abc" | shasum -a 1`   -> a9993e364706816aba3e25717850c26c9cd0d89d
///   `echo -n "abc" | shasum -a 256` -> ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
/// - XXH3-64 vectors were derived the same way v1's XXH64 vectors were
///   (see `StreamingXXH64Tests`): a small C harness (`XXH3_64bits`) compiled
///   directly against the vendored `xxhash.c` (v0.8.3) and run in this
///   sandbox, printing the digest for each input.
/// - C4 vectors: the encoding (SHA-512 -> base-58 big-endian integer,
///   58-char alphabet `123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz`,
///   zero-padded to 88 digits with leading `'1'`, `"c4"` prefix, 90 chars
///   total) was confirmed against the reference Go implementation
///   (`github.com/Avalanche-io/c4`, `id.go`) and its published README
///   example, `c4(“hello”)` =
///   `c447Fm3BJZQ62765jMZJH4m28hrDM7Szbj9CUmj4F4gnvyDYXYz4WfnK2nYRhFvRgYEectEXYBYWLDpLo6XGNAfKdt`
///   (verified by re-implementing the exact algorithm above and matching
///   that string byte-for-byte). The empty-string and `"abc"` C4 vectors
///   below were then derived with that same, now-verified, implementation.
final class HashKitTests: XCTestCase {
    /// Deterministic 10KB byte pattern, identical to `StreamingXXH64Tests`'
    /// fixture: byte i = (i * 37 + 11) % 256.
    private func tenKBPattern() -> Data {
        var bytes = [UInt8](repeating: 0, count: 10240)
        for i in 0..<10240 {
            bytes[i] = UInt8((i * 37 + 11) % 256)
        }
        return Data(bytes)
    }

    // MARK: - XXH3-64

    func testXXH3_64Vectors() {
        XCTAssertEqual(StreamingXXH3_64().finalizeHex(), "2d06800538d394c2")

        let a = StreamingXXH3_64()
        a.update(Data("a".utf8))
        XCTAssertEqual(a.finalizeHex(), "e6c632b61e964e1f")

        let abc = StreamingXXH3_64()
        abc.update(Data("abc".utf8))
        XCTAssertEqual(abc.finalizeHex(), "78af5f94892f3950")

        let pattern = StreamingXXH3_64()
        pattern.update(tenKBPattern())
        XCTAssertEqual(pattern.finalizeHex(), "953993b2b87b8da5")
    }

    func testXXH3_64ChunkedMatchesOneShot() {
        let data = tenKBPattern()
        let oneShot = StreamingXXH3_64()
        oneShot.update(data)

        let chunked = StreamingXXH3_64()
        chunked.update(data.subdata(in: 0..<4096))
        chunked.update(data.subdata(in: 4096..<7096))
        chunked.update(data.subdata(in: 7096..<data.count))

        XCTAssertEqual(chunked.finalizeHex(), oneShot.finalizeHex())
        XCTAssertEqual(chunked.finalizeHex(), "953993b2b87b8da5")
    }

    // MARK: - MD5

    func testMD5Vectors() {
        XCTAssertEqual(StreamingMD5().finalizeHex(), "d41d8cd98f00b204e9800998ecf8427e")

        let abc = StreamingMD5()
        abc.update(Data("abc".utf8))
        XCTAssertEqual(abc.finalizeHex(), "900150983cd24fb0d6963f7d28e17f72")

        let pattern = StreamingMD5()
        pattern.update(tenKBPattern())
        XCTAssertEqual(pattern.finalizeHex(), "d5899e0b81a9e509ae08335e5305d6c7")
    }

    // MARK: - SHA-1

    func testSHA1Vectors() {
        XCTAssertEqual(StreamingSHA1().finalizeHex(), "da39a3ee5e6b4b0d3255bfef95601890afd80709")

        let abc = StreamingSHA1()
        abc.update(Data("abc".utf8))
        XCTAssertEqual(abc.finalizeHex(), "a9993e364706816aba3e25717850c26c9cd0d89d")

        let pattern = StreamingSHA1()
        pattern.update(tenKBPattern())
        XCTAssertEqual(pattern.finalizeHex(), "293b10264f28db54fc0ffbe532a22dcbcb7f4077")
    }

    // MARK: - SHA-256

    func testSHA256Vectors() {
        XCTAssertEqual(
            StreamingSHA256().finalizeHex(),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )

        let abc = StreamingSHA256()
        abc.update(Data("abc".utf8))
        XCTAssertEqual(abc.finalizeHex(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let pattern = StreamingSHA256()
        pattern.update(tenKBPattern())
        XCTAssertEqual(pattern.finalizeHex(), "443006ad4be1ead16716d682e16e684b4f038512db798f0076656d8e7eb11198")
    }

    // MARK: - C4

    func testC4EmptyAndKnownVectors() {
        // Confirmed against the reference implementation's published
        // example (see file-level doc comment).
        let hello = StreamingC4()
        hello.update(Data("hello".utf8))
        XCTAssertEqual(
            hello.finalizeC4(),
            "c447Fm3BJZQ62765jMZJH4m28hrDM7Szbj9CUmj4F4gnvyDYXYz4WfnK2nYRhFvRgYEectEXYBYWLDpLo6XGNAfKdt"
        )

        XCTAssertEqual(
            StreamingC4().finalizeC4(),
            "c459dsjfscH38cYeXXYogktxf4Cd9ibshE3BHUo6a58hBXmRQdZrAkZzsWcbWtDg5oQstpDuni4Hirj75GEmTc1sFT"
        )

        let abc = StreamingC4()
        abc.update(Data("abc".utf8))
        XCTAssertEqual(
            abc.finalizeC4(),
            "c45S4rnaTNWonxss1u8LzsaJdEph1AJhWUF4sh2waXKMsutyfAxg4ybUeuXVWS9HdNcEypmeXn8FZGonD4w1rj9DZp"
        )
    }

    func testC4IdIsAlways90Characters() {
        XCTAssertEqual(StreamingC4().finalizeC4().count, 90)
        let hello = StreamingC4()
        hello.update(Data("hello".utf8))
        XCTAssertEqual(hello.finalizeC4().count, 90)
        XCTAssertTrue(hello.finalizeC4().hasPrefix("c4"))
    }

    func testC4ChunkedMatchesOneShot() {
        let data = tenKBPattern()
        let oneShot = StreamingC4()
        oneShot.update(data)

        let chunked = StreamingC4()
        chunked.update(data.subdata(in: 0..<4096))
        chunked.update(data.subdata(in: 4096..<7096))
        chunked.update(data.subdata(in: 7096..<data.count))

        XCTAssertEqual(chunked.finalizeC4(), oneShot.finalizeC4())
    }

    // MARK: - MultiHasher

    func testMultiHasherOneShotComputesEveryAlgorithm() {
        let multi = MultiHasher(HashAlgorithm.allCases)
        multi.update(Data("abc".utf8))
        let digests = multi.finalizeHex()

        XCTAssertEqual(digests[.xxh64], "44bc2cf5ad770999")
        XCTAssertEqual(digests[.xxh3_64], "78af5f94892f3950")
        XCTAssertEqual(digests[.md5], "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(digests[.sha1], "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(digests[.sha256], "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(
            digests[.c4],
            "c45S4rnaTNWonxss1u8LzsaJdEph1AJhWUF4sh2waXKMsutyfAxg4ybUeuXVWS9HdNcEypmeXn8FZGonD4w1rj9DZp"
        )
    }

    func testMultiHasherChunkedMatchesOneShotAcrossAllAlgorithms() {
        let data = tenKBPattern()

        let oneShot = MultiHasher(HashAlgorithm.allCases)
        oneShot.update(data)

        let chunked = MultiHasher(HashAlgorithm.allCases)
        chunked.update(data.subdata(in: 0..<4096))
        chunked.update(data.subdata(in: 4096..<7096))
        chunked.update(data.subdata(in: 7096..<data.count))

        XCTAssertEqual(chunked.finalizeHex(), oneShot.finalizeHex())
    }

    func testMakeHasherReturnsMatchingAlgorithm() {
        for algo in HashAlgorithm.allCases {
            let hasher = makeHasher(algo)
            hasher.update(Data("abc".utf8))

            let reference = MultiHasher([algo])
            reference.update(Data("abc".utf8))
            let expected = reference.finalizeHex()[algo]

            XCTAssertNotNil(expected)
            XCTAssertEqual(hasher.finalizeHex(), expected, "mismatch for \(algo)")
        }
    }
}
