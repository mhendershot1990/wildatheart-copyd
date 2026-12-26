import Foundation

/// wah-copyd (copy plans): what to do with each file of a registered source.
///
/// The wildatheart server decides this per clip from its copy rules; the
/// whole card is always registered (every file gets a `file` row), but only
/// planned files become copy tasks. See wildatheart `dev-docs/03-write-logic.md`
/// "Copy plans".
public enum PlanAction: String, Sendable, Codable {
    /// Copy to `<destination root>/<targetFolder>/<pathInTarget or card-relative path>`.
    case copy
    /// Register only; never copied (and never "missing").
    case skip
    /// Hash where it is, no copy — becomes a task only in `.index` jobs.
    case inPlace = "in_place"
}

public struct PlanDecision: Sendable, Equatable {
    public var action: PlanAction
    /// Folder under each destination root, relative, `/`-separated; `nil` or
    /// empty = the root itself.
    public var targetFolder: String?
    /// The file's path under `targetFolder` when it loses some of its source
    /// folders (`Graphics/Logos/logo.png` → `logo.png`); `nil` = the
    /// card-relative path is kept.
    public var pathInTarget: String?

    public init(action: PlanAction, targetFolder: String? = nil, pathInTarget: String? = nil) {
        self.action = action
        self.targetFolder = targetFolder.flatMap { $0.isEmpty ? nil : $0 }
        self.pathInTarget = pathInTarget
    }

    /// Splits a full target into its folder and what it keeps of `path`: the
    /// folders both end with, and the file name, which must not change. So a
    /// clip's own folder (`B001.RDC/…`) stays below the target folder, and all
    /// files of one kind share that folder's ASC-MHL history.
    public init(action: PlanAction, target: String, path: String) throws {
        try Self.validateTargetFolder(target)
        let targetParts = target.split(separator: "/")
        let pathParts = path.split(separator: "/")
        let kept = zip(targetParts.reversed(), pathParts.reversed()).prefix { $0 == $1 }.count
        guard kept > 0 else { throw CopyPlanError.fileNameChanged(target) }
        self.init(
            action: action,
            targetFolder: targetParts.dropLast(kept).joined(separator: "/"),
            pathInTarget: kept == pathParts.count ? nil : pathParts.suffix(kept).joined(separator: "/")
        )
    }

    /// Where `path` lands under each destination root.
    public func target(for path: String) -> String {
        [targetFolder, pathInTarget ?? path].compactMap { $0 }.joined(separator: "/")
    }
}

/// Supplies plan decisions to `CopyEngine.createJob`, one directory's worth of
/// paths at a time — so a 250k-entry plan never has to sit in memory. A path
/// with no decision is treated as `.skip` (it appeared after the plan was made).
public protocol CopyPlanSource: Sendable {
    func decisions(for relativePaths: [String]) throws -> [String: PlanDecision]
}

/// A small in-memory plan (tests, small jobs).
public struct DictionaryPlan: CopyPlanSource {
    public var entries: [String: PlanDecision]

    public init(_ entries: [String: PlanDecision]) {
        self.entries = entries
    }

    public func decisions(for relativePaths: [String]) throws -> [String: PlanDecision] {
        var found: [String: PlanDecision] = [:]
        for path in relativePaths { if let decision = entries[path] { found[path] = decision } }
        return found
    }
}

public enum CopyPlanError: Error, Equatable {
    case invalidTargetFolder(String)
    case fileNameChanged(String)
}

extension PlanDecision {
    /// Relative, `/`-separated, no `.`/`..`, no empty segments, no NUL.
    public static func validateTargetFolder(_ folder: String) throws {
        let parts = folder.split(separator: "/", omittingEmptySubsequences: false)
        let bad = folder.hasPrefix("/") || folder.contains("\0") || folder.contains("\\")
            || parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        if bad { throw CopyPlanError.invalidTargetFolder(folder) }
    }
}
