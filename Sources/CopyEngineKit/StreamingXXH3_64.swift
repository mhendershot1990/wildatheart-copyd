import Cxxhash
import Foundation

/// A streaming XXH3 (64-bit variant) hasher backed by the vendored xxHash C
/// implementation's `XXH3_64bits_*` streaming API. Same shape as
/// `StreamingXXH64`, one level up the xxHash family.
public final class StreamingXXH3_64 {
    private var state: OpaquePointer

    public init() {
        guard let createdState = XXH3_createState() else {
            fatalError("StreamingXXH3_64: XXH3_createState returned nil")
        }
        state = createdState
        XXH3_64bits_reset(state)
    }

    deinit {
        XXH3_freeState(state)
    }

    /// Feed a chunk of bytes into the running hash.
    public func update(_ buffer: UnsafeRawBufferPointer) {
        guard let baseAddress = buffer.baseAddress, buffer.count > 0 else { return }
        _ = XXH3_64bits_update(state, baseAddress, buffer.count)
    }

    /// Convenience overload for feeding a `Data` chunk into the running hash.
    public func update(_ data: Data) {
        data.withUnsafeBytes { rawBuffer in
            update(rawBuffer)
        }
    }

    /// Finalize the hash and return the 64-bit digest.
    public func finalize() -> UInt64 {
        XXH3_64bits_digest(state)
    }

    /// The digest of everything fed so far, as 16 lowercase hex characters.
    public var hexDigest: String {
        String(format: "%016llx", finalize())
    }
}

extension StreamingXXH3_64: StreamingHasher {
    public func finalizeHex() -> String { hexDigest }
}
