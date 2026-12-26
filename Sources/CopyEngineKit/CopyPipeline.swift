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
    /// `.verified`, `.written` (`VerifyMode.none`: not read back) or `.failed`.
    let state: TaskDestinationState
    var verified: Bool { state == .verified }
    var succeeded: Bool { state != .failed }
    /// Every algorithm `copyAndVerify` was asked for, as re-read from this
    /// destination file during its verify pass. Empty for a destination that
    /// was never read back (an open/write/rename failure, or `VerifyMode.none`).
    let hashes: [HashAlgorithm: String]
    let errorMessage: String?
    /// Set when this destination failed for a classifiable reason — today
    /// only `.targetExists` (something was already at the target path).
    var failureKind: FileFailureKind? = nil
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

    /// wah-copyd (M3): what kind of failure `writeFailure` is (source
    /// changed, unreadable, …); `nil` for ordinary destination failures.
    var failureKind: FileFailureKind? = nil

    /// wah-copyd (M3): bytes skipped because the file resumed from a
    /// checkpoint (0 = copied from the start).
    var resumedFromOffset: Int64 = 0

    /// wah-copyd (M3): on a stop, whether the `.copying` partials were kept
    /// for a later resume (only once a checkpoint has been recorded).
    var keptPartial: Bool = false

    /// wah-copyd (M3): non-fatal notes, e.g. "resume checkpoint rejected".
    var notes: [String] = []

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
        expectedSource: ExpectedSource? = nil,
        resume: ResumePoint? = nil,
        existingTargets: ExistingTargetPolicy = ExistingTargetPolicy(),
        onCheckpoint: ((ResumePoint) -> Void)? = nil,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) -> FileCopyOutcome {
        let fm = FileManager.default
        let chunkSize = config.chunkSize

        func sourceFailure(_ message: String, _ kind: FileFailureKind) -> FileCopyOutcome {
            FileCopyOutcome(
                sourceHashes: [:], destinationResults: [], writeFailure: message, stopped: false,
                paranoidMismatch: nil, attributeNotes: [], failureKind: kind
            )
        }

        let sourceFD = open(sourcePath, O_RDONLY)
        guard sourceFD >= 0 else {
            return sourceFailure("could not open source file at \(sourcePath)", .sourceOpenError)
        }
        defer { close(sourceFD) }

        // wah-copyd (M3) source verification, part 1: the file must still be
        // what the scan saw. Copying a file that changed after registration
        // would silently diverge from the manifest the server reconciles.
        guard let sourceIdentity = SourceIdentity.of(fd: sourceFD) else {
            return sourceFailure("could not stat source file at \(sourcePath)", .sourceOpenError)
        }
        if let mismatch = expectedSource?.mismatch(with: sourceIdentity) {
            return sourceFailure("source changed: \(mismatch)", .sourceChanged)
        }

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

        // A backup with this task's tag means an earlier attempt was
        // interrupted mid-replace (crash, or a restore that failed): what's at
        // the final path is an unverified copy, so the original goes back
        // first. Every return below leaves no backup behind (see `placed`).
        var notes: [String] = []
        for target in destinations {
            let finalURL = URL(fileURLWithPath: target.rootPath).appendingPathComponent(relativePath)
            if let note = ExistingTargets.restoreBackup(for: finalURL, tag: existingTargets.backupTag) {
                notes.append(note)
            }
        }

        // wah-copyd (M3): a checkpoint is only usable if the source is
        // byte-for-byte the same file (identity) and every destination still
        // has a partial at least that long. Prefix hashes are checked below.
        var resumeOffset: Int64 = 0
        if let resume, resume.offset > 0, !destinations.isEmpty {
            let partialsLongEnough = destinations.allSatisfy { target in
                let temp = URL(fileURLWithPath: target.rootPath).appendingPathComponent(relativePath)
                    .appendingPathExtension("copying")
                let size = (try? fm.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)?.int64Value ?? -1
                return size >= resume.offset
            }
            if resume.source != sourceIdentity {
                notes.append("resume checkpoint ignored: source changed since it was recorded")
            } else if !partialsLongEnough {
                notes.append("resume checkpoint ignored: a partial destination file is missing or short")
            } else {
                resumeOffset = resume.offset
            }
        }

        for target in destinations {
            let finalURL = URL(fileURLWithPath: target.rootPath).appendingPathComponent(relativePath)
            let tempURL = finalURL.appendingPathExtension("copying")

            // Refuse early — before a single byte is written — when something
            // is already at the target and the job may not replace it. The
            // existing file is never touched. (Re-checked at rename time.)
            do {
                try ExistingTargets.check(finalURL, policy: existingTargets)
            } catch let error as ExistingTargetError {
                if resumeOffset > 0 { try? fm.removeItem(at: tempURL) }
                earlyFailures.append(
                    DestinationCopyResult(
                        destinationId: target.destinationId, rootPath: target.rootPath, absolutePath: finalURL.path,
                        state: .failed, hashes: [:], errorMessage: error.description, failureKind: error.failureKind
                    )
                )
                continue
            } catch {}

            if resumeOffset > 0, config.destinationWriteFailureHook?(finalURL) != true {
                let fd = open(tempURL.path, O_WRONLY)
                if fd >= 0 {
                    if bypassCache { PosixIO.setNoCache(fd) }
                    opened.append(OpenDestination(target: target, tempURL: tempURL, finalURL: finalURL, fd: fd))
                    continue
                }
                // Fall through: opened fresh (truncated) like any other file.
            }

            if config.destinationWriteFailureHook?(finalURL) == true {
                earlyFailures.append(
                    DestinationCopyResult(
                        destinationId: target.destinationId, rootPath: target.rootPath, absolutePath: finalURL.path,
                        state: .failed, hashes: [:], errorMessage: "forced test failure opening destination"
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
                        state: .failed, hashes: [:], errorMessage: "could not open destination: \(error)"
                    )
                )
            }
        }

        var hasher = MultiHasher(hashAlgorithms)
        var stoppedDuringCopy = false

        if resumeOffset > 0 {
            let resumable = earlyFailures.isEmpty && opened.count == destinations.count
                && Self.prefixesMatch(
                    sourceFD: sourceFD, destinationFDs: opened.map(\.tempURL.path), length: resumeOffset,
                    hasher: hasher, buffers: buffers
                )
            if resumable {
                for o in opened {
                    _ = ftruncate(o.fd, off_t(resumeOffset))
                    _ = lseek(o.fd, off_t(resumeOffset), SEEK_SET)
                }
                onProgress(resumeOffset)
            } else {
                notes.append("resume checkpoint rejected: partial data didn't match the source; restarted")
                for o in opened {
                    _ = ftruncate(o.fd, 0)
                    _ = lseek(o.fd, 0, SEEK_SET)
                }
                resumeOffset = 0
                hasher = MultiHasher(hashAlgorithms)
            }
        }
        let checkpointInterval = max(Int64(chunkSize), config.checkpointInterval)
        var bytesWritten = resumeOffset
        var lastCheckpoint: Int64 = resumeOffset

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
            /// Source offset this slot's bytes were read from.
            var offset: Int64 = 0

            init(buffer: ChunkBuffer) {
                self.buffer = buffer
            }

            func fill(from fd: Int32, at offset: Int64, hasher: MultiHasher) {
                error = nil
                self.offset = offset
                do {
                    try PosixIO.fill(buffer, from: fd, at: offset)
                    if buffer.count > 0 { hasher.update(buffer.bytes) }
                } catch {
                    buffer.count = 0
                    self.error = error
                }
            }
        }

        let runHasher = hasher
        do {
            var pending = ReadAheadSlot(buffer: buffers[0])
            var spare = ReadAheadSlot(buffer: buffers[1])
            pending.fill(from: sourceFD, at: resumeOffset, hasher: runHasher)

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
                    let nextOffset = pending.offset + Int64(chunk.count)
                    DispatchQueue.global(qos: .utility).async {
                        nextSlot.fill(from: sourceFD, at: nextOffset, hasher: runHasher)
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
                                absolutePath: o.finalURL.path, state: .failed, hashes: [:],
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
                                    absolutePath: o.finalURL.path, state: .failed, hashes: [:],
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

                // wah-copyd (M3): checkpoint. Once enough new bytes are on
                // every destination, flush them and record the offset, so a
                // pause, crash or unplugged drive can resume from here.
                bytesWritten += Int64(chunk.count)
                if let onCheckpoint, !opened.isEmpty, earlyFailures.isEmpty,
                   bytesWritten - lastCheckpoint >= checkpointInterval {
                    for o in opened { config.syncOperations(o.fd, .fsync) }
                    onCheckpoint(ResumePoint(offset: bytesWritten, source: sourceIdentity))
                    lastCheckpoint = bytesWritten
                }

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
                attributeNotes: [],
                failureKind: .sourceReadError
            )
        }

        if stoppedDuringCopy {
            // Nothing has been renamed into place yet — closing the still-open temps
            // and deleting them is the whole cleanup. The task goes back to `pending`,
            // discarding any early per-destination failures too: a stop means "redo
            // this task from scratch" for every destination, not "some already failed".
            //
            // wah-copyd (M3): unless a checkpoint was recorded for this file —
            // then every destination's partial is kept so `resume` continues
            // from `lastCheckpoint` instead of byte 0. Bytes written after the
            // checkpoint are discarded on resume (truncate), so stopping
            // mid-chunk is safe.
            for o in opened { close(o.fd) }
            let keep = lastCheckpoint > 0 && earlyFailures.isEmpty && opened.count == destinations.count
            if !keep { cleanupTemps() }
            return FileCopyOutcome(
                sourceHashes: [:], destinationResults: [], writeFailure: nil, stopped: true, paranoidMismatch: nil,
                attributeNotes: [], keptPartial: keep, notes: notes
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

        // wah-copyd (M3) source verification, part 2: the source must not
        // have changed while it was being read (same size, mtime, inode), and
        // exactly its size must have been read. Otherwise the copies are of
        // a moving target and the hashes describe neither version.
        if let after = SourceIdentity.of(fd: sourceFD), after != sourceIdentity || bytesWritten != sourceIdentity.size {
            cleanupTemps()
            return sourceFailure(
                "source changed while it was being copied (read \(bytesWritten) of \(after.size) bytes)", .sourceChanged
            )
        }
        let sourceHashes = hasher.finalizeHex()

        // Rename into place. Never deletes an existing file: without
        // permission to replace it the destination fails (`RENAME_EXCL`, so a
        // file that appeared since the early check is caught too); with it,
        // the existing file is renamed aside to a hidden backup that is only
        // deleted once the new copy passes its check (`commit`) and is restored on
        // every other path (`rollBack`).
        var renamed: [OpenDestination] = []
        var backups: [String: URL] = [:]  // finalURL.path -> backup of the file it replaced
        for o in opened {
            do {
                if let backup = try ExistingTargets.place(tempURL: o.tempURL, at: o.finalURL, policy: existingTargets) {
                    backups[o.finalURL.path] = backup
                }
                renamed.append(o)
            } catch {
                try? fm.removeItem(at: o.tempURL)
                let targetError = error as? ExistingTargetError
                earlyFailures.append(
                    DestinationCopyResult(
                        destinationId: o.target.destinationId, rootPath: o.target.rootPath,
                        absolutePath: o.finalURL.path, state: .failed, hashes: [:],
                        errorMessage: targetError?.failureKind != nil ? "\(error)" : "rename failed: \(error)",
                        failureKind: targetError?.failureKind
                    )
                )
            }
        }

        /// The new copy at `o` is good: drop the backup of what it replaced.
        func commit(_ o: OpenDestination) {
            if let backup = backups[o.finalURL.path] { try? fm.removeItem(at: backup) }
        }
        /// The new copy at `o` won't stay: put back what it replaced, or delete
        /// it if it replaced nothing.
        func rollBack(_ o: OpenDestination) {
            if !ExistingTargets.rollBack(finalURL: o.finalURL, backup: backups[o.finalURL.path]) {
                notes.append("could not restore the original \(o.finalURL.path); it is kept as a hidden backup")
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
            if verifyMode == .none {
                // The copies are complete and nothing is read back, so there
                // is nothing left to stop.
                for o in renamed {
                    let size = (try? fm.attributesOfItem(atPath: o.finalURL.path)[.size] as? NSNumber)?.int64Value
                    let sizeMatches = size == sourceIdentity.size
                    let found = size.map { "\($0) bytes" } ?? "no file"
                    results.append(
                        DestinationCopyResult(
                            destinationId: o.target.destinationId, rootPath: o.target.rootPath,
                            absolutePath: o.finalURL.path, state: sizeMatches ? .written : .failed, hashes: [:],
                            errorMessage: sizeMatches
                                ? nil : "size mismatch (expected \(sourceIdentity.size) bytes, found \(found))"
                        )
                    )
                }
            } else if config.shouldStop() {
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
                                state: outcome.verified ? .verified : .failed,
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
            //
            // wah-copyd (M3): for a file big enough to checkpoint, the copies are
            // complete — only verification was interrupted — so they're renamed
            // back to `.copying` and checkpointed at full length; the resume then
            // just re-checks the prefix (= whole file) and goes straight to verify.
            //
            // Replacing: either way the original goes back to the final path
            // now. A kept `.copying` partial is just our new bytes; on resume
            // the original is renamed aside again at rename time (the job's
            // `overwrite` is persisted), so between runs the destination only
            // ever holds the original plus our `.copying` partial — never a
            // backup.
            let keep = onCheckpoint != nil && earlyFailures.isEmpty && renamed.count == destinations.count
                && sourceIdentity.size >= max(Int64(chunkSize), config.checkpointInterval)
                && renamed.allSatisfy { (try? fm.moveItem(at: $0.finalURL, to: $0.tempURL)) != nil }
            if keep {
                for o in renamed { rollBack(o) }  // final is now empty: restores backups only
                onCheckpoint?(ResumePoint(offset: sourceIdentity.size, source: sourceIdentity))
            } else {
                for o in renamed {
                    try? fm.removeItem(at: o.tempURL)
                    rollBack(o)
                }
            }
            return FileCopyOutcome(
                sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true, paranoidMismatch: nil,
                attributeNotes: [], keptPartial: keep, notes: notes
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
                for o in renamed { rollBack(o) }
                return FileCopyOutcome(
                    sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true,
                    paranoidMismatch: nil, attributeNotes: [], notes: notes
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
                for o in renamed { rollBack(o) }
                return FileCopyOutcome(
                    sourceHashes: sourceHashes, destinationResults: [], writeFailure: nil, stopped: true,
                    paranoidMismatch: nil, attributeNotes: [], notes: notes
                )
            }
        }

        // Settle every renamed destination. A good copy stays and the file
        // it replaced (if any) is deleted. A copy that failed its check is
        // not a copy: it's removed and any original put back — which also lets
        // a retry start clean. A paranoid mismatch means the source itself is
        // suspect, so every new copy is rolled back the same way.
        let goodPaths = Set(results.filter(\.succeeded).map(\.absolutePath))
        for o in renamed {
            if paranoidMismatch == nil, goodPaths.contains(o.finalURL.path) {
                commit(o)
            } else {
                rollBack(o)
            }
        }
        if let paranoidMismatch {
            results = results.map { r in
                guard r.verified else { return r }
                return DestinationCopyResult(
                    destinationId: r.destinationId, rootPath: r.rootPath, absolutePath: r.absolutePath, state: .failed,
                    hashes: r.hashes, errorMessage: "copy rolled back: \(paranoidMismatch)"
                )
            }
        }

        return FileCopyOutcome(
            sourceHashes: sourceHashes,
            destinationResults: results,
            writeFailure: nil,
            stopped: false,
            paranoidMismatch: paranoidMismatch,
            attributeNotes: attributeNotes,
            failureKind: paranoidMismatch != nil ? .paranoidMismatch : nil,
            resumedFromOffset: resumeOffset,
            notes: notes
        )
    }

    /// wah-copyd (M3): before resuming, proves every destination's first
    /// `length` bytes equal the source's. Feeds the source prefix through
    /// `hasher` (so the job's hashes continue as if the file had been read in
    /// one go) and compares an xxh64 of each destination prefix with the
    /// source prefix's. Reads with buffer 0 (source) and 1 (destinations).
    static func prefixesMatch(
        sourceFD: Int32, destinationFDs paths: [String], length: Int64, hasher: MultiHasher, buffers: [ChunkBuffer]
    ) -> Bool {
        func xxh64(fd: Int32, buffer: ChunkBuffer, alsoFeed: MultiHasher?) -> String? {
            let digest = StreamingXXH64()
            var offset: Int64 = 0
            while offset < length {
                guard (try? PosixIO.fill(buffer, from: fd, at: offset)) != nil, buffer.count > 0 else { return nil }
                let usable = Int(min(Int64(buffer.count), length - offset))
                let bytes = UnsafeRawBufferPointer(start: buffer.pointer, count: usable)
                digest.update(bytes)
                alsoFeed?.update(bytes)
                offset += Int64(usable)
            }
            return digest.hexDigest
        }

        guard let sourceDigest = xxh64(fd: sourceFD, buffer: buffers[0], alsoFeed: hasher) else { return false }
        for path in paths {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            guard xxh64(fd: fd, buffer: buffers[1], alsoFeed: nil) == sourceDigest else { return false }
        }
        return true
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
