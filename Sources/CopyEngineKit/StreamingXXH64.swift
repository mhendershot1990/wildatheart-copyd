import Cxxhash
import Foundation

/// A streaming XXH64 hasher backed by the vendored xxHash C implementation.
///
/// Feed data incrementally via `update(_:)`, then call `finalize()` to obtain
/// the 64-bit digest. `hexDigest` renders the digest as 16 lowercase hex
/// characters.
public final class StreamingXXH64 {
    private var state: OpaquePointer

    public init() {
        guard let createdState = XXH64_createState() else {
            fatalError("StreamingXXH64: XXH64_createState returned nil")
        }
        state = createdState
        XXH64_reset(state, 0)
    }

    deinit {
        XXH64_freeState(state)
    }

    /// Feed a chunk of bytes into the running hash.
    public func update(_ buffer: UnsafeRawBufferPointer) {
        guard let baseAddress = buffer.baseAddress, buffer.count > 0 else { return }
        _ = XXH64_update(state, baseAddress, buffer.count)
    }

    /// Convenience overload for feeding a `Data` chunk into the running hash.
    public func update(_ data: Data) {
        data.withUnsafeBytes { rawBuffer in
            update(rawBuffer)
        }
    }

    /// Finalize the hash and return the 64-bit digest.
    ///
    /// Calling this does not invalidate the hasher's ability to keep hashing;
    /// XXH64_digest may be called multiple times to peek at intermediate
    /// digests, per xxHash's documented behavior.
    public func finalize() -> UInt64 {
        XXH64_digest(state)
    }

    /// The digest of everything fed so far, as 16 lowercase hex characters.
    public var hexDigest: String {
        String(format: "%016llx", finalize())
    }
}
