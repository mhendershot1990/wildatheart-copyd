import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// What `CopyPipeline.copyAndVerify` may do with a file that already sits at a
/// destination's final path.
///
/// By default nothing: that destination fails for the file with
/// `"target exists: <path>"` (`FileFailureKind.targetExists`) and the existing
/// file is never touched. With `overwrite` (an explicit job option), or for a
/// path this task itself already finished in an earlier attempt of
/// the same job (`ownedPaths` — a retry), the existing file is replaced
/// safely: it is renamed aside to a hidden backup (`backupURL`) before the new
/// copy takes its name, and only deleted once the new copy has passed the job's
/// check (`VerifyMode`). Any other outcome (verify failure, stop, paranoid mismatch, crash) puts it back.
struct ExistingTargetPolicy: Sendable {
    var overwrite: Bool = false
    /// Standardized final paths this task already finished earlier
    /// in the same job (its `fileInstance` rows).
    var ownedPaths: Set<String> = []
    /// Suffix of this task's backup names. The engine derives it from the task
    /// id, so a backup left behind by a crash can be found and restored by
    /// the next attempt of the same task (see `ExistingTargets.restoreBackup`).
    var backupTag: String = ExistingTargets.tag(for: UUID().uuidString)

    func mayReplace(_ finalURL: URL) -> Bool {
        overwrite || ownedPaths.contains(finalURL.standardizedFileURL.path)
    }
}

enum ExistingTargetError: Error, CustomStringConvertible {
    case exists(String)
    case isDirectory(String)
    case posix(String, Int32)

    var description: String {
        switch self {
        case let .exists(path): "target exists: \(path)"
        case let .isDirectory(path): "target exists and is a directory: \(path)"
        case let .posix(what, code): "\(what): \(String(cString: strerror(code)))"
        }
    }

    var failureKind: FileFailureKind? {
        switch self {
        case .exists, .isDirectory: .targetExists
        case .posix: nil
        }
    }
}

enum ExistingTargets {
    static let backupMarker = ".wah-replaced-"

    /// Short, stable backup tag for a task id.
    static func tag(for taskId: String) -> String {
        String(taskId.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(8))
    }

    /// `<dir>/.<name>.wah-replaced-<tag>` — same directory, so the rename
    /// aside never crosses a volume.
    static func backupURL(for finalURL: URL, tag: String) -> URL {
        finalURL.deletingLastPathComponent()
            .appendingPathComponent(".\(finalURL.lastPathComponent)\(backupMarker)\(tag)")
    }

    /// The final URL a backup belongs to and its tag, or `nil` if `url` isn't
    /// a backup name.
    static func parseBackup(_ url: URL) -> (finalURL: URL, tag: String)? {
        let name = url.lastPathComponent
        guard name.hasPrefix("."), let marker = name.range(of: backupMarker, options: .backwards) else { return nil }
        let original = String(name[name.index(after: name.startIndex)..<marker.lowerBound])
        let tag = String(name[marker.upperBound...])
        guard !original.isEmpty, !tag.isEmpty else { return nil }
        return (url.deletingLastPathComponent().appendingPathComponent(original), tag)
    }

    /// `lstat`-based, so a dangling symlink still counts as "something is there".
    static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    static func isDirectory(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Fails with `.exists`/`.isDirectory` when something is at `finalURL`
    /// that `policy` doesn't allow replacing (directories never are).
    static func check(_ finalURL: URL, policy: ExistingTargetPolicy) throws {
        guard exists(finalURL) else { return }
        if isDirectory(finalURL) { throw ExistingTargetError.isDirectory(finalURL.path) }
        guard policy.mayReplace(finalURL) else { throw ExistingTargetError.exists(finalURL.path) }
    }

    /// `rename(2)` that never replaces an existing `to` (`RENAME_EXCL`, atomic
    /// on APFS/HFS+). Volumes without `RENAME_EXCL` fall back to check-then-
    /// rename, leaving only a tiny race.
    static func renameNoReplace(_ from: URL, to: URL) throws {
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        switch code {
        case EEXIST:
            throw ExistingTargetError.exists(to.path)
        case ENOTSUP, EINVAL:
            guard !exists(to) else { throw ExistingTargetError.exists(to.path) }
            if rename(from.path, to.path) == 0 { return }
            throw ExistingTargetError.posix("rename failed", errno)
        default:
            throw ExistingTargetError.posix("rename failed", code)
        }
    }

    /// Moves the new copy `tempURL` to `finalURL`. If something is already
    /// there (and `policy` allows replacing it), it is first renamed aside to
    /// its backup, whose URL is returned. On failure nothing has changed:
    /// the original (if any) is back at `finalURL`.
    static func place(tempURL: URL, at finalURL: URL, policy: ExistingTargetPolicy) throws -> URL? {
        try check(finalURL, policy: policy)
        var backup: URL?
        if exists(finalURL) {
            let candidate = backupURL(for: finalURL, tag: policy.backupTag)
            try renameNoReplace(finalURL, to: candidate)
            backup = candidate
        }
        do {
            try renameNoReplace(tempURL, to: finalURL)
        } catch {
            if let backup { _ = rename(backup.path, finalURL.path) }
            throw error
        }
        return backup
    }

    /// Undoes `place`: puts the original back at `finalURL` (atomically
    /// replacing the new copy) or, without a backup, deletes the new copy.
    /// Returns `false` if a backup could not be restored — it is then left at
    /// its hidden name for the next attempt / crash recovery to restore.
    @discardableResult
    static func rollBack(finalURL: URL, backup: URL?) -> Bool {
        guard let backup else {
            try? FileManager.default.removeItem(at: finalURL)
            return true
        }
        return rename(backup.path, finalURL.path) == 0
    }

    /// A backup left behind by an interrupted earlier attempt (crash, failed
    /// restore) means `finalURL` holds an unverified copy: put the original
    /// back. Returns a note when something was restored.
    static func restoreBackup(for finalURL: URL, tag: String) -> String? {
        let backup = backupURL(for: finalURL, tag: tag)
        guard exists(backup) else { return nil }
        guard rename(backup.path, finalURL.path) == 0 else {
            return "could not restore \(finalURL.path) from its backup \(backup.lastPathComponent)"
        }
        return "restored \(finalURL.path) from an interrupted replace"
    }
}
