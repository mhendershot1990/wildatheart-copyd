import CryptoKit
import Foundation

/// Streaming C4 ID (SMPTE ST 2114 "Cinema Content Creation Cloud" identifier):
/// SHA-512 over the full content, then the raw 64-byte digest is encoded as a
/// base-58 big-endian integer, left-padded with the base-58 zero digit ('1')
/// to 88 characters, and prefixed with `"c4"` for a fixed 90-character id.
///
/// Algorithm confirmed (not trusted from memory) against the reference Go
/// implementation (`Avalanche-io/c4`, `id.go`): base-58 charset
/// `123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz` (58 chars,
/// omitting 0/O/I/l), digest treated as a big-endian unsigned integer,
/// repeated division by 58 filling 88 digit slots from the least-significant
/// end, leftover slots (i.e. leading zero digits) left as `'1'`. See
/// `StreamingC4Tests` for the derivation and cross-check against the
/// published `c4("hello")` test vector from https://github.com/Avalanche-io/c4
/// and https://www.cccc.io.
public final class StreamingC4 {
    private static let charset: [Character] =
        Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    private static let digitCount = 88

    private var hasher = SHA512()

    public init() {}

    public func update(_ buffer: UnsafeRawBufferPointer) {
        guard buffer.count > 0 else { return }
        hasher.update(bufferPointer: buffer)
    }

    public func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    /// The full 90-character `c4...` id: `"c4"` followed by 88 base-58 digits.
    public func finalizeC4() -> String {
        let digestBytes = Array(hasher.finalize())
        let digits = Self.base58Digits(bigEndianBytes: digestBytes, digitCount: Self.digitCount)
        let encoded = String(digits.map { Self.charset[$0] })
        return "c4" + encoded
    }

    /// Converts `bytes` (a big-endian unsigned integer) into exactly
    /// `digitCount` base-58 digit values (0...57), most-significant digit
    /// first, left-padded with `0` (base-58's "zero" digit, `'1'` in the
    /// charset) when the number needs fewer digits. Classic repeated-division
    /// on a byte buffer — no bignum library needed for a one-shot 64-byte
    /// digest.
    private static func base58Digits(bigEndianBytes bytes: [UInt8], digitCount: Int) -> [Int] {
        var input = bytes
        var digitsLittleEndian: [Int] = []

        while !input.allSatisfy({ $0 == 0 }) {
            var remainder = 0
            var quotient = [UInt8](repeating: 0, count: input.count)
            for i in 0..<input.count {
                let acc = remainder * 256 + Int(input[i])
                quotient[i] = UInt8(acc / 58)
                remainder = acc % 58
            }
            input = quotient
            digitsLittleEndian.append(remainder)
        }

        var digitsMostSignificantFirst = digitsLittleEndian.reversed().map { $0 }
        precondition(
            digitsMostSignificantFirst.count <= digitCount,
            "C4 digest requires more base-58 digits than the fixed id length allows"
        )
        while digitsMostSignificantFirst.count < digitCount {
            digitsMostSignificantFirst.insert(0, at: 0)
        }
        return digitsMostSignificantFirst
    }
}

extension StreamingC4: StreamingHasher {
    /// `StreamingHasher`'s common `finalizeHex()` returns the full `c4...`
    /// id string for this algorithm (there's no separate "hex" form).
    public func finalizeHex() -> String { finalizeC4() }
}
