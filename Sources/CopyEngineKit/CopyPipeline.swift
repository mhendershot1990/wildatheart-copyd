import Foundation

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
    let hash: String?
    let errorMessage: String?
}

/// Outcome of `CopyPipeline.copyAndVerify` for one file.
struct FileCopyOutcome: Sendable {
    let sourceHash: String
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
        config: CopyEngineConfig,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) -> FileCopyOutcome {
        let fm = FileManager.default
        let chunkSize = config.chunkSize

        guard let sourceHandle = FileHandle(forReadingAtPath: sourcePath) else {
            return FileCopyOutcome(
                sourceHash: "",
                destinationResults: [],
                writeFailure: "could not open source file at \(sourcePath)",
                stopped: false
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
                    sourceHash: "",
                    destinationResults: [],
                    writeFailure: "could not open destination \(target.rootPath): \(error)",
                    stopped: false
                )
            }
        }

        let hasher = StreamingXXH64()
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
                sourceHash: "",
                destinationResults: [],
                writeFailure: "read/write error: \(error)",
                stopped: false
            )
        }

        if stoppedDuringCopy {
            // Nothing has been renamed into place yet — closing the still-open temps
            // and deleting them is the whole cleanup. The task goes back to `pending`.
            for o in opened { try? o.handle.close() }
            cleanupTemps()
            return FileCopyOutcome(sourceHash: "", destinationResults: [], writeFailure: nil, stopped: true)
        }

        // EOF: fsync + close every destination, then rename temps into place.
        for o in opened {
            _ = fcntl(o.handle.fileDescriptor, F_FULLFSYNC)
            try? o.handle.close()
        }
        let sourceHash = hasher.hexDigest

        for o in opened {
            try? fm.removeItem(at: o.finalURL)
            do {
                try fm.moveItem(at: o.tempURL, to: o.finalURL)
            } catch {
                cleanupTemps()
                return FileCopyOutcome(
                    sourceHash: sourceHash,
                    destinationResults: [],
                    writeFailure: "rename failed for \(o.finalURL.path): \(error)",
                    stopped: false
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
            let outcome = verify(finalPath: o.finalURL.path, expectedHash: sourceHash, chunkSize: chunkSize, config: config)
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
                    hash: outcome.hash,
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
            return FileCopyOutcome(sourceHash: sourceHash, destinationResults: [], writeFailure: nil, stopped: true)
        }

        return FileCopyOutcome(sourceHash: sourceHash, destinationResults: results, writeFailure: nil, stopped: false)
    }

    private static func verify(
        finalPath: String,
        expectedHash: String,
        chunkSize: Int,
        config: CopyEngineConfig
    ) -> (verified: Bool, hash: String?, errorMessage: String?, stopped: Bool) {
        guard let handle = FileHandle(forReadingAtPath: finalPath) else {
            return (false, nil, "could not reopen destination for verification", false)
        }
        defer { try? handle.close() }

        let hasher = StreamingXXH64()
        do {
            while true {
                if config.shouldStop() {
                    return (false, nil, nil, true)
                }
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                hasher.update(chunk)
                config.onChunk?()
            }
        } catch {
            return (false, nil, "read error during verification: \(error)", false)
        }

        let hash = hasher.hexDigest
        if hash == expectedHash {
            return (true, hash, nil, false)
        }
        return (false, hash, "hash mismatch", false)
    }
}
