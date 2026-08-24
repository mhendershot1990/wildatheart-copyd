import CryptoKit
import Foundation

/// Renders a `Digest`'s bytes (any `CryptoKit`/`swift-crypto` digest type
/// conforms to `Sequence<UInt8>`) as lowercase hex.
private func hexString<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
    digest.map { String(format: "%02x", $0) }.joined()
}

/// Streaming MD5, backed by `Crypto.Insecure.MD5`. `HashFunction.update`/
/// `finalize` are `mutating` on the underlying value type, so this class just
/// holds one and forwards to it.
public final class StreamingMD5: StreamingHasher {
    private var hasher = Insecure.MD5()

    public init() {}

    public func update(_ buffer: UnsafeRawBufferPointer) {
        guard buffer.count > 0 else { return }
        hasher.update(bufferPointer: buffer)
    }

    public func finalizeHex() -> String {
        hexString(hasher.finalize())
    }
}

/// Streaming SHA-1, backed by `Crypto.Insecure.SHA1`.
public final class StreamingSHA1: StreamingHasher {
    private var hasher = Insecure.SHA1()

    public init() {}

    public func update(_ buffer: UnsafeRawBufferPointer) {
        guard buffer.count > 0 else { return }
        hasher.update(bufferPointer: buffer)
    }

    public func finalizeHex() -> String {
        hexString(hasher.finalize())
    }
}

/// Streaming SHA-256, backed by `Crypto.SHA256`.
public final class StreamingSHA256: StreamingHasher {
    private var hasher = SHA256()

    public init() {}

    public func update(_ buffer: UnsafeRawBufferPointer) {
        guard buffer.count > 0 else { return }
        hasher.update(bufferPointer: buffer)
    }

    public func finalizeHex() -> String {
        hexString(hasher.finalize())
    }
}
