import Foundation
import LibraryKit
#if canImport(Darwin)
import Darwin
#endif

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
    /// destination file during its verify pass. Empty for a destination that
    /// never got that far (an open/write/rename failure — V2-M5).
    let hashes: [HashAlgorithm: String]
    let errorMessage: String?
}

/// Outcome of `CopyPipeline.copyAndVerify` for one file.
struct FileCopyOutcome: Sendable {
    /// Every algorithm `copyAndVerify` was asked for, as computed while
    /// reading the source during the copy pass. Always contains `.xxh64`
    /// (callers are expected to always include it in `hashAlgorithms`).
    let sourceHashes: [HashAlgorithm: String]
    /// V2-M5: one entry per requested destination, whenever the call didn't
    /// abort outright (`writeFailure`/`stopped`) — per-destination
    /// independence means a destination that failed to open/write/rename
    /// gets its own `verified: false` entry here too, alongside any that
    /// verified successfully, rather than aborting the whole call the way
    /// v1's single all-or-nothing `writeFailure` did.
    let destinationResults: [DestinationCopyResult]

    /// Non-nil only when the whole task failed outright — the SOURCE file
    /// couldn't be opened, or a read error hit the source mid-copy. Nothing
    /// destination-specific is ever reported here any more (V2-M5): an
    /// individual destination failing to open/write/rename now shows up as
    /// a `!verified` entry in `destinationResults` instead, so its siblings
    /// can keep going. When `writeFailure` is set, no destination was
    /// attempted at all and any partials already created have been cleaned
    /// up.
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

    /// V2-M5: non-fatal notes from attribute preservation (`config.
    /// preserveAttributes` other than `.none`) — e.g. an xattr copy that
    /// failed under `.full`. Never causes the task to fail; the caller may
    /// surface these as informational text. Empty when preservation was
    /// `.none`, wasn't attempted (no destination renamed successfully), or
    /// every attempt succeeded.
    let attributeNotes: [String]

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
        preserveAttributes: AttributePreservation = .datesPerms,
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
                paranoidMismatch: nil,
                attributeNotes: []
            )
        }
        defer { try? sourceHandle.close() }

        struct OpenDestination {
            let target: CopyDestinationTarget
            let tempURL: URL
            let finalURL: URL
            var handle: FileHandle
        }

        // V2-M5 per-destination independence: an open/write/rename failure at one
        // destination no longer aborts the whole call — it's recorded here as an
        // early failure result, and the remaining, still-open destinations keep
        // going. `opened` only ever holds destinations still in the running.
        var opened: [OpenDestination] = []
        var earlyFailures: [DestinationCopyResult] = []

        func cleanupTemps() {
            for o in opened {
                try? fm.removeItem(at: o.tempURL)
            }
        }

        for target in destinations {
            let finalURL = URL(fileURLWithPath: target.rootPath).appendingPathComponent(relativePath)
            let tempURL = finalURL.appendingPathExtension("copying")

            if config.destinationWriteFailureHook?(finalURL) == true {
                earlyFailures.append(
                    DestinationCopyResult(
                        destinationId: target.destinationId, rootPath: target.rootPath, absolutePath: finalURL.path,
                        verified: false, hashes: [:], errorMessage: "forced test failure opening destination"
                    )
                )
                continue
            }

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
                try? fm.removeItem(at: tempURL)
                earlyFailures.append(
                    DestinationCopyResult(
                        destinationId: target.destinationId, rootPath: target.rootPath, absolutePath: finalURL.path,
                        verified: false, hashes: [:], errorMessage: "could not open destination: \(error)"
                    )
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

                // A per-destination write failure removes just that destination
                // from `opened` (deleting its partial) — every other destination
                // keeps receiving chunks.
                var stillOpen: [OpenDestination] = []
                stillOpen.reserveCapacity(opened.count)
                for o in opened {
                    do {
                        try o.handle.write(contentsOf: chunk)
                        stillOpen.append(o)
                    } catch {
                        try? o.handle.close()
                        try? fm.removeItem(at: o.tempURL)
                        earlyFailures.append(
                            DestinationCopyResult(
                                destinationId: o.target.destinationId, rootPath: o.target.rootPath,
                                absolutePath: o.finalURL.path, verified: false, hashes: [:],
                                errorMessage: "write error: \(error)"
                            )
                        )
                    }
                }
                opened = stillOpen

                onProgress(Int64(chunk.count))
                config.onChunk?()
            }
        } catch {
            // A SOURCE read error is still a total failure — without the source
            // there's nothing left to copy or hash for any destination.
            for o in opened { try? o.handle.close() }
            cleanupTemps()
            return FileCopyOutcome(
                sourceHashes: [:],
                destinationResults: [],
                writeFailure: "read error: \(error)",
                stopped: false,
                paranoidMismatch: nil,
                attributeNotes: []
            )
        }

        if stoppedDuringCopy {
            // Nothing has been renamed into place yet — closing the still-open temps
            // and deleting them is the whole cleanup. The task goes back to `pending`,
            // discarding any early per-destination failures too: a stop means "redo
            // this task from scratch" for every destination, not "some already failed".
            for o in opened { try? o.handle.close() }
            cleanupTemps()
            return FileCopyOutcome(
                sourceHashes: [:], destinationResults: [], writeFailure: nil, stopped: true, paranoidMismatch: nil,
                attributeNotes: []
            )
        }

        // EOF: fsync + close every still-open destination, then rename its temp
        // into place. A rename failure is, again, just that one destination's
        // problem now.
        for o in opened {
            _ = fcntl(o.handle.fileDescriptor, F_FULLFSYNC)
            try? o.handle.close()
        }
        let sourceHashes = hasher.finalizeHex()

        var renamed: [OpenDestination] = []
        for o in opened {
            try? fm.removeItem(at: o.finalURL)
            do {
                try fm.moveItem(at: o.tempURL, to: o.finalURL)
                renamed.append(o)
            } catch {
                try? fm.removeItem(at: o.tempURL)
                earlyFailures.append(
                    DestinationCopyResult(
                        destinationId: o.target.destinationId, rootPath: o.target.rootPath,
                        absolutePath: o.finalURL.path, verified: false, hashes: [:],
                        errorMessage: "rename failed: \(error)"
                    )
                )
            }
        }

        // V2-M5: attribute preservation, once a destination's file has its final
        // name — before it's re-read for verification (hashing only ever reads
        // file content, so the ordering relative to verify doesn't matter for
        // correctness). Non-fatal by design: a failure here is recorded as a note,
        // never as a destination failure.
        var attributeNotes: [String] = []
        if preserveAttributes != .none {
            for o in renamed {
                if let note = applyAttributePreservation(
                    sourcePath: sourcePath, destinationPath: o.finalURL.path, mode: preserveAttributes
                ) {
                    attributeNotes.append(note)
                }
            }
        }

        // Test hook: let a test corrupt a destination now that it has its final name,
        // before we re-read it for verification.
        for o in renamed {
            config.preVerifyHook?(o.finalURL)
        }

        var results: [DestinationCopyResult] = earlyFailures
        var stoppedDuringVerify = false
        for o in renamed {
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
            // Early (open/write/rename) failures are discarded too, same reasoning
            // as the `stoppedDuringCopy` branch above.
            for o in renamed {
                try? fm.removeItem(at: o.finalURL)
            }
            return FileCopyOutcome(
                sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true, paranoidMismatch: nil,
                attributeNotes: []
            )
        }

        // V2-M3 paranoid mode: only once every still-in-the-running destination has
        // already verified (or there were none to verify — e.g. `.index` mode, or
        // every destination failed early) — re-read the SOURCE file from disk and
        // re-hash it, to catch the source having changed, or having been misread,
        // between the original pass and now.
        var paranoidMismatch: String?
        if verifyMode == .paranoid {
            if config.shouldStop() {
                for o in renamed { try? fm.removeItem(at: o.finalURL) }
                return FileCopyOutcome(
                    sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true,
                    paranoidMismatch: nil, attributeNotes: []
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
                for o in renamed { try? fm.removeItem(at: o.finalURL) }
                return FileCopyOutcome(
                    sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true,
                    paranoidMismatch: nil, attributeNotes: []
                )
            }
        }

        return FileCopyOutcome(
            sourceHashes: sourceHashes,
            destinationResults: results,
            writeFailure: nil,
            stopped: false,
            paranoidMismatch: paranoidMismatch,
            attributeNotes: attributeNotes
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

    /// V2-M5: applies `mode`'s attribute preservation from `sourcePath` onto
    /// `destinationPath`, which has already been renamed into its final
    /// place. Never throws — any failure becomes a returned note string
    /// rather than failing the task, per the milestone's "non-fatal on
    /// failure" rule. `nil` when `mode == .none` (the caller already skips
    /// calling this in that case, but this guard keeps the function correct
    /// standalone too) or nothing went wrong.
    ///
    /// `.datesPerms` sets modification date + POSIX permissions via
    /// `FileManager`; `.full` additionally copies extended attributes with
    /// `copyfile(_:_:_:COPYFILE_XATTR)` — the standard macOS libc call for
    /// exactly this, rather than hand-rolling `listxattr`/`getxattr`/
    /// `setxattr` loops.
    private static func applyAttributePreservation(
        sourcePath: String,
        destinationPath: String,
        mode: AttributePreservation
    ) -> String? {
        guard mode != .none else { return nil }

        let fm = FileManager.default
        if let sourceAttributes = try? fm.attributesOfItem(atPath: sourcePath) {
            var toSet: [FileAttributeKey: Any] = [:]
            if let modDate = sourceAttributes[.modificationDate] {
                toSet[.modificationDate] = modDate
            }
            if let permissions = sourceAttributes[.posixPermissions] {
                toSet[.posixPermissions] = permissions
            }
            if !toSet.isEmpty {
                try? fm.setAttributes(toSet, ofItemAtPath: destinationPath)
            }
        }

        guard mode == .full else { return nil }
        let result = copyfile(sourcePath, destinationPath, nil, copyfile_flags_t(COPYFILE_XATTR))
        if result != 0 {
            return "xattr copy failed for \(destinationPath) (errno \(errno))"
        }
        return nil
    }
}
