import Dispatch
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

        let sourceFD = open(sourcePath, O_RDONLY)
        guard sourceFD >= 0 else {
            return FileCopyOutcome(
                sourceHashes: [:],
                destinationResults: [],
                writeFailure: "could not open source file at \(sourcePath)",
                stopped: false,
                paranoidMismatch: nil,
                attributeNotes: []
            )
        }
        defer { close(sourceFD) }

        // wah-copyd (M2): large files bypass the page cache (see
        // `PosixIO.noCacheThreshold`), and every buffer this file needs — the
        // read-ahead pair, then one per destination for parallel verify —
        // comes from the budgeted pool up front (blocking while the budget is
        // exhausted) and is reused for every chunk.
        var sourceStat = stat()
        let sourceSize: Int64 = fstat(sourceFD, &sourceStat) == 0 ? Int64(sourceStat.st_size) : 0
        let bypassCache = sourceSize >= PosixIO.noCacheThreshold
        if bypassCache { PosixIO.setNoCache(sourceFD) }
        let buffers = config.bufferPool.acquire(count: max(2, destinations.count), size: chunkSize)
        defer { config.bufferPool.release(buffers) }

        struct OpenDestination {
            let target: CopyDestinationTarget
            let tempURL: URL
            let finalURL: URL
            let fd: Int32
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
                let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                guard fd >= 0 else {
                    throw CopyPipelineError.cannotCreateFile(tempURL.path)
                }
                if bypassCache { PosixIO.setNoCache(fd) }
                opened.append(OpenDestination(target: target, tempURL: tempURL, finalURL: finalURL, fd: fd))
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

        // V2-M8 read-ahead double buffering: a background, one-at-a-time slot
        // that reads + hashes the NEXT chunk from the source while THIS chunk is
        // being written out to every destination below. `sourceFD`/`hasher`
        // are only ever touched by one caller at a time — either this function
        // (priming, and every `readAheadGroup.wait()` join point) or the single
        // outstanding background read — so no locking is needed around either.
        // `@unchecked Sendable` is safe on the same grounds every other
        // cross-thread test/coordination helper in this codebase uses it for
        // (`StopFlag`, `ChunkGate`, etc.): access is externally synchronized,
        // here via `DispatchGroup.wait()`.
        final class ReadAheadSlot: @unchecked Sendable {
            let buffer: ChunkBuffer
            var error: Error?

            init(buffer: ChunkBuffer) {
                self.buffer = buffer
            }

            func fill(from fd: Int32, hasher: MultiHasher) {
                error = nil
                do {
                    try PosixIO.fill(buffer, from: fd)
                    if buffer.count > 0 { hasher.update(buffer.bytes) }
                } catch {
                    buffer.count = 0
                    self.error = error
                }
            }
        }

        do {
            var pending = ReadAheadSlot(buffer: buffers[0])
            var spare = ReadAheadSlot(buffer: buffers[1])
            pending.fill(from: sourceFD, hasher: hasher)

            while true {
                // Cooperative pause/cancel: `CopyEngine` sets this job's stop flag,
                // and we notice here — between chunks — rather than mid-write. The
                // chunk in `pending` was already read+hashed (either just above, or
                // by the previous iteration's background read); stopping here still
                // guarantees no chunk is EVER written to a destination after a stop
                // was observed — the extra source-side read/hash work is simply
                // discarded by the stop-cleanup path below, which never persists
                // `sourceHashes` for a stopped task.
                if config.shouldStop() {
                    stoppedDuringCopy = true
                    break
                }
                if let error = pending.error { throw error }
                let chunk = pending.buffer
                guard chunk.count > 0 else { break }

                // Kick off reading + hashing the NEXT chunk on a background queue
                // while THIS chunk is written to every destination below —
                // overlapping a slow source read with slow destination writes
                // (the common case on external media). Joined via `wait()` before
                // this chunk's `onProgress`/`onChunk` fire, so the background read
                // is always fully finished — never still in flight — by the time
                // `onChunk` (which some tests use to block/synchronize) runs.
                //
                // A short read (`chunk.count < chunkSize`) on a regular file is a
                // reliable EOF signal, so there's definitely no next chunk to read
                // — skip spawning the background hop entirely rather than paying
                // GCD dispatch overhead just to rediscover EOF a moment later.
                let nextSlot = spare
                nextSlot.buffer.count = 0
                nextSlot.error = nil
                var readAheadGroup: DispatchGroup?
                if chunk.count == chunkSize {
                    let group = DispatchGroup()
                    readAheadGroup = group
                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        nextSlot.fill(from: sourceFD, hasher: hasher)
                        group.leave()
                    }
                }

                // V2-M8: write this chunk to every still-open destination
                // CONCURRENTLY (was serial) whenever there's more than one — with
                // only one destination there's nothing to parallelize, so a direct
                // write avoids `concurrentPerform`'s dispatch overhead entirely.
                // `concurrentPerform` blocks until every iteration finishes; each
                // iteration only touches its own destination's fd/temp
                // file, and failures are collected into a preallocated per-index
                // buffer (each iteration writes only its own index, so no locking
                // is needed) and reconciled below — preserving the exact
                // per-destination-failure-isolation semantics the serial loop had.
                if opened.count == 1 {
                    let o = opened[0]
                    do {
                        try PosixIO.writeAll(o.fd, chunk.pointer, chunk.count)
                    } catch {
                        close(o.fd)
                        try? fm.removeItem(at: o.tempURL)
                        earlyFailures.append(
                            DestinationCopyResult(
                                destinationId: o.target.destinationId, rootPath: o.target.rootPath,
                                absolutePath: o.finalURL.path, verified: false, hashes: [:],
                                errorMessage: "write error: \(error)"
                            )
                        )
                        opened = []
                    }
                } else if !opened.isEmpty {
                    var writeErrors = [Error?](repeating: nil, count: opened.count)
                    writeErrors.withUnsafeMutableBufferPointer { buffer in
                        DispatchQueue.concurrentPerform(iterations: opened.count) { idx in
                            do {
                                try PosixIO.writeAll(opened[idx].fd, chunk.pointer, chunk.count)
                            } catch {
                                buffer[idx] = error
                            }
                        }
                    }

                    var stillOpen: [OpenDestination] = []
                    stillOpen.reserveCapacity(opened.count)
                    for (idx, o) in opened.enumerated() {
                        if let error = writeErrors[idx] {
                            close(o.fd)
                            try? fm.removeItem(at: o.tempURL)
                            earlyFailures.append(
                                DestinationCopyResult(
                                    destinationId: o.target.destinationId, rootPath: o.target.rootPath,
                                    absolutePath: o.finalURL.path, verified: false, hashes: [:],
                                    errorMessage: "write error: \(error)"
                                )
                            )
                        } else {
                            stillOpen.append(o)
                        }
                    }
                    opened = stillOpen
                }

                readAheadGroup?.wait()

                onProgress(Int64(chunk.count))
                config.onChunk?()

                spare = pending
                pending = nextSlot
            }
        } catch {
            // A SOURCE read error is still a total failure — without the source
            // there's nothing left to copy or hash for any destination.
            for o in opened { close(o.fd) }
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
            for o in opened { close(o.fd) }
            cleanupTemps()
            return FileCopyOutcome(
                sourceHashes: [:], destinationResults: [], writeFailure: nil, stopped: true, paranoidMismatch: nil,
                attributeNotes: []
            )
        }

        // EOF: flush + close every still-open destination, then rename its temp
        // into place. A rename failure is, again, just that one destination's
        // problem now.
        //
        // V2-M8 `syncPolicy`: `.perFile` issues the expensive `F_FULLFSYNC` here,
        // per file per destination — exactly v1/M4-M7's behavior. `.perJob`
        // (the default) issues only a cheap, plain `fsync` here; the single
        // `F_FULLFSYNC` per destination this policy still requires happens once,
        // at job end, in `CopyEngine.runJob` — not here, since this routine has
        // no notion of "the job is over." `.none` flushes nothing at all.
        for o in opened {
            switch config.syncPolicy {
            case .perFile:
                config.syncOperations(o.fd, .fullSync)
            case .perJob:
                config.syncOperations(o.fd, .fsync)
            case .none:
                break
            }
            close(o.fd)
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

        // V2-M8: verify every renamed destination CONCURRENTLY — each call gets
        // its own `MultiHasher` (already true of `verify`, unchanged) and its own
        // independent re-read of its own file, so there's no shared mutable state
        // between iterations. A stop is checked once up front (matching the
        // previous loop's "between destinations" check for the common case where
        // nothing is in flight yet) and, same as before, inside each destination's
        // own `verify` between ITS chunks — if ANY destination's verify reports
        // `stopped` (its own `shouldStop()` fired mid-read), the whole task is
        // treated as stopped, exactly as the serial loop did when it broke out
        // early on the first `outcome.stopped`. `preVerifyHook` already fired for
        // every destination above, in order, before this loop — unchanged.
        var results: [DestinationCopyResult] = earlyFailures
        var stoppedDuringVerify = false
        if !renamed.isEmpty {
            // Matches the original serial loop's behavior exactly: the stop
            // check only ever runs (and can only ever fire) when there's at
            // least one destination to verify — a zero-destination task
            // (`.index`/`.verify`/`.mhlVerify` modes) never even consulted
            // `shouldStop()` here, and still doesn't.
            if config.shouldStop() {
                stoppedDuringVerify = true
            } else {
                typealias VerifyOutcome = (verified: Bool, hashes: [HashAlgorithm: String], errorMessage: String?, stopped: Bool)
                var verifyOutcomes = [VerifyOutcome?](repeating: nil, count: renamed.count)
                if renamed.count == 1 {
                    // Nothing to parallelize with a single destination — skip
                    // `concurrentPerform`'s dispatch overhead entirely.
                    let o = renamed[0]
                    verifyOutcomes[0] = verify(
                        finalPath: o.finalURL.path, expectedHashes: sourceHashes, hashAlgorithms: hashAlgorithms,
                        buffer: buffers[0], bypassCache: bypassCache, config: config
                    )
                } else {
                    verifyOutcomes.withUnsafeMutableBufferPointer { buffer in
                        DispatchQueue.concurrentPerform(iterations: renamed.count) { idx in
                            let o = renamed[idx]
                            buffer[idx] = verify(
                                finalPath: o.finalURL.path,
                                expectedHashes: sourceHashes,
                                hashAlgorithms: hashAlgorithms,
                                buffer: buffers[idx],
                                bypassCache: bypassCache,
                                config: config
                            )
                        }
                    }
                }

                if verifyOutcomes.contains(where: { $0?.stopped == true }) {
                    stoppedDuringVerify = true
                } else {
                    for (idx, o) in renamed.enumerated() {
                        guard let outcome = verifyOutcomes[idx] else { continue }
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
                }
            }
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
            switch rereadSource(
                path: sourcePath, hashAlgorithms: hashAlgorithms, buffer: buffers[0], bypassCache: bypassCache, config: config
            ) {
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
        buffer: ChunkBuffer,
        bypassCache: Bool,
        config: CopyEngineConfig
    ) -> RereadResult {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            return .failure("could not reopen source for paranoid re-read")
        }
        defer { close(fd) }
        if bypassCache { PosixIO.setNoCache(fd) }

        let hasher = MultiHasher(hashAlgorithms)
        do {
            while true {
                if config.shouldStop() { return .stopped }
                try PosixIO.fill(buffer, from: fd)
                guard buffer.count > 0 else { break }
                hasher.update(buffer.bytes)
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
        buffer: ChunkBuffer,
        bypassCache: Bool,
        config: CopyEngineConfig
    ) -> (verified: Bool, hashes: [HashAlgorithm: String], errorMessage: String?, stopped: Bool) {
        let fd = open(finalPath, O_RDONLY)
        guard fd >= 0 else {
            return (false, [:], "could not reopen destination for verification", false)
        }
        defer { close(fd) }
        if bypassCache { PosixIO.setNoCache(fd) }

        let hasher = MultiHasher(hashAlgorithms)
        do {
            while true {
                if config.shouldStop() {
                    return (false, [:], nil, true)
                }
                try PosixIO.fill(buffer, from: fd)
                guard buffer.count > 0 else { break }
                hasher.update(buffer.bytes)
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
