import Dispatch
import Foundation

/// Common interface every streaming hash implementation in `HashKit` conforms
/// to, so `MultiHasher` can fan a single read pass out to any subset of
/// `HashAlgorithm`s without knowing which concrete hasher it's holding.
public protocol StreamingHasher: AnyObject {
    /// Feed a chunk of bytes into the running hash.
    func update(_ buffer: UnsafeRawBufferPointer)

    /// The digest of everything fed so far, as lowercase hex (or, for `.c4`,
    /// the full `c4...` identifier string).
    func finalizeHex() -> String
}

extension StreamingHasher {
    /// Convenience overload for feeding a `Data` chunk into the running hash.
    /// Every conformer gets this for free from `update(_:UnsafeRawBufferPointer)`
    /// — `StreamingXXH64`/`StreamingXXH3_64`/`StreamingC4` additionally define
    /// their own (predating `HashKit`, or needed before conformance is
    /// declared), which simply shadow this default when called on their
    /// concrete type.
    public func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }
}

/// Retrofits `StreamingXXH64` (whose public API predates `HashKit` and stays
/// untouched) onto the common `StreamingHasher` interface via its existing
/// `hexDigest` property — no changes to `StreamingXXH64` itself.
extension StreamingXXH64: StreamingHasher {
    public func finalizeHex() -> String { hexDigest }
}

/// Factory for a fresh streaming hasher of the given algorithm.
public func makeHasher(_ algorithm: HashAlgorithm) -> StreamingHasher {
    switch algorithm {
    case .xxh64: return StreamingXXH64()
    case .xxh3_64: return StreamingXXH3_64()
    case .md5: return StreamingMD5()
    case .sha1: return StreamingSHA1()
    case .sha256: return StreamingSHA256()
    case .c4: return StreamingC4()
    }
}

/// Fans a single stream of `update` calls out to one streaming hasher per
/// requested algorithm, so a file only needs to be read once (per pass) to
/// compute every algorithm a job asked for.
public final class MultiHasher {
    private let algorithms: [HashAlgorithm]
    private let hashers: [HashAlgorithm: StreamingHasher]

    /// `algorithms` may be given in any order and with duplicates; the
    /// underlying hasher set is deduplicated, but `finalizeHex()` reports
    /// every requested algorithm.
    public init(_ algorithms: [HashAlgorithm]) {
        self.algorithms = algorithms
        var built: [HashAlgorithm: StreamingHasher] = [:]
        for algo in Set(algorithms) {
            built[algo] = makeHasher(algo)
        }
        self.hashers = built
    }

    /// V2-M8: buffers at least this large, hashed with at least this many
    /// distinct algorithms, are fanned out across `DispatchQueue.
    /// concurrentPerform` in `update(_:UnsafeRawBufferPointer)` below — below
    /// either threshold, the thread hand-off cost outweighs the win, so the
    /// fan-out stays a plain serial loop.
    private static let parallelAlgorithmThreshold = 3
    private static let parallelBufferSizeThreshold = 1_048_576 // 1 MiB

    /// Feed a chunk of bytes into every underlying hasher. Each hasher's OWN
    /// running digest is always updated strictly serially — it's only ever
    /// touched by this one call on this one thread — so fanning the work
    /// ACROSS hashers concurrently (when there's enough of it: 3+ algorithms
    /// and a >=1 MiB buffer, the common case for a `chunkSize`-sized read)
    /// cannot change any individual hasher's result, only how many CPU cores
    /// compute them at once. `UnsafeRawBufferPointer` is a non-owning view
    /// into memory the caller guarantees stays valid for the duration of this
    /// call, so every worker safely reads the same bytes with no copying.
    public func update(_ buffer: UnsafeRawBufferPointer) {
        let algos = Array(Set(algorithms))
        if algos.count >= Self.parallelAlgorithmThreshold, buffer.count >= Self.parallelBufferSizeThreshold {
            DispatchQueue.concurrentPerform(iterations: algos.count) { idx in
                hashers[algos[idx]]?.update(buffer)
            }
        } else {
            for algo in algos {
                hashers[algo]?.update(buffer)
            }
        }
    }

    /// Convenience overload for feeding a `Data` chunk into every hasher.
    public func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    /// The digest of everything fed so far, keyed by algorithm.
    public func finalizeHex() -> [HashAlgorithm: String] {
        var result: [HashAlgorithm: String] = [:]
        for algo in Set(algorithms) {
            result[algo] = hashers[algo]?.finalizeHex()
        }
        return result
    }
}
