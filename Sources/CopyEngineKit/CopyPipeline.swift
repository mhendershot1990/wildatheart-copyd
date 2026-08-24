import Foundation
import LibraryKit

/// One destination target the pipeline copies a file to.
struct CopyDestinationTarget: Sendable {
    let destinationId: String
    let rootPath: String
}

/// Per-destination outcome of a copy+verify pass.
struct DestinationCopyResult: Sendable {
    let destinationId: String
    let rootPath: String
    let absolutePath: String
    let verified: Bool
    /// Every algorithm `copyAndVerify` was asked for, as re-read from this
    /// destination file during its verify pass.
    let hashes: [HashAlgorithm: String]
    let errorMessage: String?
}

/// Outcome of `CopyPipeline.copyAndVerify` for one file.
struct FileCopyOutcome: Sendable {
    /// Every algorithm `copyAndVerify` was asked for, as computed while
    /// reading the source during the copy pass. Always contains `.xxh64`
    /// (callers are expected to always include it in `hashAlgorithms`).
    let sourceHashes: [HashAlgorithm: String]
    let destinationResults: [DestinationCopyResult]

    /// Non-nil only when the whole task failed during the write phase (source
    /// unreadable, a destination couldn't be opened/written to, fsync/rename
    /// failed). When set, no destination was verified and no rename happened
    /// for any destination — `.copying` partials have already been cleaned up.
    let writeFailure: String?

    /// `true` when `config.shouldStop()` fired (a cooperative pause/cancel) during
    /// the copy or verify loop. When set, `writeFailure` is `nil`, `destinationResults`
    /// is empty, and every file this call created — `.copying` temps, or already-
    /// renamed final files if the stop landed during verify — has already been
    /// deleted: the caller must treat the task as not-yet-started (reset to
    /// `pending`), never as failed.
    let stopped: Bool

    /// V2-M3 `.paranoid` verify mode only: set when every destination already
    /// verified against the first-pass source hashes, but a second, later
    /// re-read of the SOURCE file no longer matches — e.g. `"source re-read
    /// mismatch (sha256)"`, naming the first algorithm that disagreed. `nil`
    /// in `.standard` mode (the source is never re-read) and whenever the
    /// paranoid re-read matched. When set, the caller must treat the task as
    /// failed even though `destinationResults` may show every destination
    /// `verified`.
    let paranoidMismatch: String?

    /// Convenience: the always-present `.xxh64` digest from the source pass,
    /// or `""` if `sourceHashes` is empty (a `writeFailure`/`stopped` outcome).
    var sourceHash: String { sourceHashes[.xxh64] ?? "" }
}

enum CopyPipelineError: Error {
    case cannotCreateFile(String)
    case cannotOpenFile(String)
}

/// The per-file copy+verify routine: single read of the source, fanned out to every
/// destination, hashed once on read and re-hashed per destination on verify.
///
/// IMPORTANT: this routine is a pure function of its paths and `config` — it never
/// touches the database. That's intentional: in v2 this same logic (or an equivalent
/// behind an XPC/out-of-process boundary) can move to a separate process; only the
/// caller that persists state around each call needs to change.
enum CopyPipeline {
    static func copyAndVerify(
        sourcePath: String,
        relativePath: String,
        destinations: [CopyDestinationTarget],
        hashAlgorithms: [HashAlgorithm],
        verifyMode: VerifyMode,
        config: CopyEngineConfig,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) -> FileCopyOutcome {
        let fm = FileManager.default
        let chunkSize = config.chunkSize

        guard let sourceHandle = FileHandle(forReadingAtPath: sourcePath) else {
            return FileCopyOutcome(
                sourceHashes: [:],
                destinationResults: [],
                writeFailure: "could not open source file at \(sourcePath)",
                stopped: false,
                paranoidMismatch: nil
            )
        }
        defer { try? sourceHandle.close() }

        struct OpenDestination {
            let target: CopyDestinationTarget
            let tempURL: URL
            let finalURL: URL
            let handle: FileHandle
        }

        var opened: [OpenDestination] = []

        func cleanupTemps() {
            for o in opened {
                try? fm.removeItem(at: o.tempURL)
            }
        }

        for target in destinations {
            let finalURL = URL(fileURLWithPath: target.rootPath).appendingPathComponent(relativePath)
            let tempURL = finalURL.appendingPathExtension("copying")
            do {
                try fm.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: tempURL)
                guard fm.createFile(atPath: tempURL.path, contents: nil) else {
                    throw CopyPipelineError.cannotCreateFile(tempURL.path)
                }
                guard let handle = FileHandle(forWritingAtPath: tempURL.path) else {
                    throw CopyPipelineError.cannotOpenFile(tempURL.path)
                }
                opened.append(OpenDestination(target: target, tempURL: tempURL, finalURL: finalURL, handle: handle))
            } catch {
                for o in opened { try? o.handle.close() }
                cleanupTemps()
                return FileCopyOutcome(
                    sourceHashes: [:],
                    destinationResults: [],
                    writeFailure: "could not open destination \(target.rootPath): \(error)",
                    stopped: false,
                    paranoidMismatch: nil
                )
            }
        }

        let hasher = MultiHasher(hashAlgorithms)
        var stoppedDuringCopy = false
        do {
            while true {
                // Cooperative pause/cancel: `CopyEngine` sets this job's stop flag,
                // and we notice here — between chunks — rather than mid-write.
                if config.shouldStop() {
                    stoppedDuringCopy = true
                    break
                }

                guard let chunk = try sourceHandle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                hasher.update(chunk)
                for o in opened {
                    try o.handle.write(contentsOf: chunk)
                }
                onProgress(Int64(chunk.count))
                config.onChunk?()
            }
        } catch {
            for o in opened { try? o.handle.close() }
            cleanupTemps()
            return FileCopyOutcome(
                sourceHashes: [:],
                destinationResults: [],
                writeFailure: "read/write error: \(error)",
                stopped: false,
                paranoidMismatch: nil
            )
        }

        if stoppedDuringCopy {
            // Nothing has been renamed into place yet — closing the still-open temps
            // and deleting them is the whole cleanup. The task goes back to `pending`.
            for o in opened { try? o.handle.close() }
            cleanupTemps()
            return FileCopyOutcome(
                sourceHashes: [:], destinationResults: [], writeFailure: nil, stopped: true, paranoidMismatch: nil
            )
        }

        // EOF: fsync + close every destination, then rename temps into place.
        for o in opened {
            _ = fcntl(o.handle.fileDescriptor, F_FULLFSYNC)
            try? o.handle.close()
        }
        let sourceHashes = hasher.finalizeHex()

        for o in opened {
            try? fm.removeItem(at: o.finalURL)
            do {
                try fm.moveItem(at: o.tempURL, to: o.finalURL)
            } catch {
                cleanupTemps()
                return FileCopyOutcome(
                    sourceHashes: sourceHashes,
                    destinationResults: [],
                    writeFailure: "rename failed for \(o.finalURL.path): \(error)",
                    stopped: false,
                    paranoidMismatch: nil
                )
            }
        }

        // Test hook: let a test corrupt a destination now that it has its final name,
        // before we re-read it for verification.
        for o in opened {
            config.preVerifyHook?(o.finalURL)
        }

        var results: [DestinationCopyResult] = []
        var stoppedDuringVerify = false
        for o in opened {
            // Cooperative pause/cancel checked between destinations too, not just
            // between chunks within one destination's verify read.
            if config.shouldStop() {
                stoppedDuringVerify = true
                break
            }
            let outcome = verify(
                finalPath: o.finalURL.path,
                expectedHashes: sourceHashes,
                hashAlgorithms: hashAlgorithms,
                chunkSize: chunkSize,
                config: config
            )
            if outcome.stopped {
                stoppedDuringVerify = true
                break
            }
            results.append(
                DestinationCopyResult(
                    destinationId: o.target.destinationId,
                    rootPath: o.target.rootPath,
                    absolutePath: o.finalURL.path,
                    verified: outcome.verified,
                    hashes: outcome.hashes,
                    errorMessage: outcome.errorMessage
                )
            )
        }

        if stoppedDuringVerify {
            // A task is only `done` once every destination is fully verified — a stop
            // mid-verify means a full redo, so every already-renamed final file
            // (verified or not yet checked) is deleted, not just `.copying` temps.
            for o in opened {
                try? fm.removeItem(at: o.finalURL)
            }
            return FileCopyOutcome(
                sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true, paranoidMismatch: nil
            )
        }

        // V2-M3 paranoid mode: only once every destination has already verified
        // (or there were none to verify — e.g. `.index` mode) — re-read the
        // SOURCE file from disk and re-hash it, to catch the source having
        // changed, or having been misread, between the original pass and now.
        var paranoidMismatch: String?
        if verifyMode == .paranoid {
            if config.shouldStop() {
                for o in opened { try? fm.removeItem(at: o.finalURL) }
                return FileCopyOutcome(
                    sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true,
                    paranoidMismatch: nil
                )
            }
            config.preSourceReReadHook?(URL(fileURLWithPath: sourcePath))
            switch rereadSource(path: sourcePath, hashAlgorithms: hashAlgorithms, chunkSize: chunkSize, config: config) {
            case let .success(rereadHashes):
                if let mismatchedAlgo = hashAlgorithms.first(where: { sourceHashes[$0] != rereadHashes[$0] }) {
                    paranoidMismatch = "source re-read mismatch (\(mismatchedAlgo.rawValue))"
                }
            case let .failure(message):
                paranoidMismatch = message
            case .stopped:
                for o in opened { try? fm.removeItem(at: o.finalURL) }
                return FileCopyOutcome(
                    sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true,
                    paranoidMismatch: nil
                )
            }
        }

        return FileCopyOutcome(
            sourceHashes: sourceHashes,
            destinationResults: results,
            writeFailure: nil,
            stopped: false,
            paranoidMismatch: paranoidMismatch
        )
    }

    private enum RereadResult {
        case success([HashAlgorithm: String])
        case failure(String)
        case stopped
    }

    /// The second, later read of the source file that `.paranoid` verify mode
    /// performs after every destination has already verified against the
    /// first pass's hashes.
    private static func rereadSource(
        path: String,
        hashAlgorithms: [HashAlgorithm],
        chunkSize: Int,
        config: CopyEngineConfig
    ) -> RereadResult {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return .failure("could not reopen source for paranoid re-read")
        }
        defer { try? handle.close() }

        let hasher = MultiHasher(hashAlgorithms)
        do {
            while true {
                if config.shouldStop() { return .stopped }
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                hasher.update(chunk)
                config.onChunk?()
            }
        } catch {
            return .failure("read error during paranoid source re-read: \(error)")
        }
        return .success(hasher.finalizeHex())
    }

    private static func verify(
        finalPath: String,
        expectedHashes: [HashAlgorithm: String],
        hashAlgorithms: [HashAlgorithm],
        chunkSize: Int,
        config: CopyEngineConfig
    ) -> (verified: Bool, hashes: [HashAlgorithm: String], errorMessage: String?, stopped: Bool) {
        guard let handle = FileHandle(forReadingAtPath: finalPath) else {
            return (false, [:], "could not reopen destination for verification", false)
        }
        defer { try? handle.close() }

        let hasher = MultiHasher(hashAlgorithms)
        do {
            while true {
                if config.shouldStop() {
                    return (false, [:], nil, true)
                }
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                hasher.update(chunk)
                config.onChunk?()
            }
        } catch {
            return (false, [:], "read error during verification: \(error)", false)
        }

        let hashes = hasher.finalizeHex()
        if let mismatchedAlgo = hashAlgorithms.first(where: { hashes[$0] != expectedHashes[$0] }) {
            return (false, hashes, "hash mismatch (\(mismatchedAlgo.rawValue))", false)
        }
        return (true, hashes, nil, false)
    }
}
