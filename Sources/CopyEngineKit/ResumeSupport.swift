import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// wah-copyd (M3): why a file failed, for clients that need to tell kinds
/// apart (the wildatheart server maps these to issue kinds). Stored in
/// `copyTask.failureKind` and carried on `fileFinished` events.
public enum FileFailureKind: String, Sendable, Codable {
    /// The source's size / modification time / inode differs from the scan,
    /// or changed while it was being read.
    case sourceChanged = "source_changed"
    /// The source could not be read even after retrying with smaller reads.
    case sourceReadError = "source_read_error"
    /// The source disagrees with the card's own ASC-MHL / MHL manifest.
    case sourceManifestMismatch = "source_manifest_mismatch"
    /// The source could not be opened.
    case sourceOpenError = "source_open_error"
    /// A destination couldn't be written, or a re-read didn't match.
    case destination = "destination"
    /// Paranoid mode: the source re-read differs from the first read.
    case paranoidMismatch = "paranoid_mismatch"
    /// Something already exists at a destination's target path and the job
    /// didn't opt into `overwrite`; the existing file was left untouched.
    case targetExists = "target_exists"
}

/// Identity of a source file as `fstat` sees it. A resume checkpoint is only
/// honoured if the source still has exactly this identity.
public struct SourceIdentity: Sendable, Equatable {
    public var size: Int64
    public var mtimeNanos: Int64
    public var inode: UInt64
    public var device: Int64

    public init(size: Int64, mtimeNanos: Int64, inode: UInt64, device: Int64) {
        self.size = size
        self.mtimeNanos = mtimeNanos
        self.inode = inode
        self.device = device
    }

    init(_ st: stat) {
        size = Int64(st.st_size)
        mtimeNanos = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        inode = UInt64(st.st_ino)
        device = Int64(st.st_dev)
    }

    static func of(fd: Int32) -> SourceIdentity? {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return SourceIdentity(st)
    }
}

/// A persisted point a partially-copied file can continue from: every
/// destination's `<final>.copying` holds at least `offset` bytes written from
/// a source with identity `source`.
public struct ResumePoint: Sendable, Equatable {
    public var offset: Int64
    public var source: SourceIdentity

    public init(offset: Int64, source: SourceIdentity) {
        self.offset = offset
        self.source = source
    }
}

/// What the scan recorded about a source file, checked before copying.
struct ExpectedSource: Sendable {
    var size: Int64
    var modDate: Date?

    /// `nil` if `identity` is consistent with the scan, else a description.
    func mismatch(with identity: SourceIdentity) -> String? {
        if identity.size != size {
            return "size changed since scan (\(size) → \(identity.size) bytes)"
        }
        if let modDate {
            let scanned = modDate.timeIntervalSince1970
            let now = Double(identity.mtimeNanos) / 1_000_000_000
            // Scan dates round-trip through the database at millisecond
            // precision; anything beyond a second is a real change.
            if abs(scanned - now) > 1 {
                return "modification time changed since scan"
            }
        }
        return nil
    }
}

/// A source read that still failed after retrying with smaller reads.
struct SourceReadError: Error, CustomStringConvertible {
    let offset: Int64
    let code: Int32

    var description: String {
        "source read error at byte \(offset): \(String(cString: strerror(code)))"
    }
}

extension PosixIO {
    /// Reads `buffer.capacity` bytes (or to EOF) at `offset` with `pread`.
    /// On an I/O error, retries the remainder up to 3 times in 64 KiB pieces
    /// (a marginal card sector often reads on a smaller, later attempt)
    /// before throwing `SourceReadError` with the failing byte offset.
    static func fill(_ buffer: ChunkBuffer, from fd: Int32, at offset: Int64) throws {
        var total = 0
        var attemptsLeft = 3
        var pieceSize = buffer.capacity
        while total < buffer.capacity {
            let want = min(pieceSize, buffer.capacity - total)
            let n = pread(fd, buffer.pointer + total, want, off_t(offset + Int64(total)))
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                let code = errno
                guard attemptsLeft > 0 else {
                    buffer.count = total
                    throw SourceReadError(offset: offset + Int64(total), code: code)
                }
                attemptsLeft -= 1
                pieceSize = 64 * 1024
                usleep(100_000)
            }
        }
        buffer.count = total
    }
}
