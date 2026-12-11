import XCTest

final class FixtureCardTests: XCTestCase {
    /// The fast generator must produce exactly the bytes of the original per-byte formula, so
    /// fixture hashes other tests rely on don't change.
    func testDeterministicDataMatchesPerByteFormula() {
        for seed: UInt64 in [1, 4, 0xDEAD_BEEF] {
            for count in [0, 1, 255, 256, 257, 4096, 100_003, (1 << 20) + 7] {
                var expected = [UInt8](repeating: 0, count: count)
                for i in 0..<count {
                    expected[i] = UInt8((UInt64(i) &* 2_654_435_761 &+ seed) & 0xFF)
                }
                XCTAssertEqual(
                    FixtureCard.deterministicData(seed: seed, count: count), Data(expected),
                    "seed \(seed), count \(count)"
                )
            }
        }
    }
}
