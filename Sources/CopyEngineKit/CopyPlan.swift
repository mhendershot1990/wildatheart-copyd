import Foundation

/// wah-copyd (copy plans): what to do with each file of a registered source.
///
/// The wildatheart server decides this per clip from its copy rules; the
/// whole card is always registered (every file gets a `file` row), but only
/// planned files become copy tasks. See wildatheart `dev-docs/03-write-logic.md`
/// "Copy plans".
public enum PlanAction: String, Sendable, Codable {
    /// Copy to the target planned for each destination.
    case copy
    /// Register only; never copied (and never "missing").
    case skip
    /// Hash where it is, no copy — becomes a task only in `.index` jobs.
    case inPlace = "in_place"
}

/// Where a file goes under one destination root.
public struct PlanTarget: Sendable, Equatable {
    /// Relative, `/`-separated; `nil` = the root itself.
    public var folder: String?
    /// The file's path under `folder` when it loses some of its source
    /// folders (`Graphics/Logos/logo.png` → `logo.png`); `nil` = the
    /// card-relative path is kept.
    public var pathInFolder: String?

    public init(folder: String? = nil, pathInFolder: String? = nil) {
        self.folder = folder.flatMap { $0.isEmpty ? nil : $0 }
        self.pathInFolder = pathInFolder
    }

    /// Splits a full target into its folder and what it keeps of `path`: the
    /// folders both end with, and the file name, which must not change. So a
    /// clip's own folder (`B001.RDC/…`) stays below the target folder, and all
    /// files of one kind share that folder's ASC-MHL history.
    public init(_ target: String, path: String) throws {
        try Self.validate(target)
        let targetParts = target.split(separator: "/")
        let pathParts = path.split(separator: "/")
        let kept = zip(targetParts.reversed(), pathParts.reversed()).prefix { $0 == $1 }.count
        guard kept > 0 else { throw CopyPlanError.fileNameChanged(target) }
        self.init(
            folder: targetParts.dropLast(kept).joined(separator: "/"),
            pathInFolder: kept == pathParts.count ? nil : pathParts.suffix(kept).joined(separator: "/")
        )
    }

    /// Where `path` lands under the destination root.
    public func resolved(for path: String) -> String {
        [folder, pathInFolder ?? path].compactMap { $0 }.joined(separator: "/")
    }

    /// Relative, `/`-separated, no `.`/`..`, no empty segments, no NUL.
    public static func validate(_ target: String) throws {
        let parts = target.split(separator: "/", omittingEmptySubsequences: false)
        let bad = target.hasPrefix("/") || target.contains("\0") || target.contains("\\")
            || parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        if bad { throw CopyPlanError.invalidTarget(target) }
    }
}

public struct PlanDecision: Sendable, Equatable {
    public var action: PlanAction
    /// By destination root path. A destination that isn't here doesn't get the file.
    public var targets: [String: PlanTarget]

    public init(action: PlanAction, targets: [String: PlanTarget] = [:]) {
        self.action = action
        self.targets = targets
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
    case invalidTarget(String)
    case fileNameChanged(String)
}
