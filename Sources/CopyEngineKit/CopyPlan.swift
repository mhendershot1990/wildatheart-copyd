import Foundation

/// wah-copyd (copy plans): what to do with each file of a registered source.
///
/// The wildatheart server decides this per clip from its copy rules; the
/// whole card is always registered (every file gets a `file` row), but only
/// planned files become copy tasks. See wildatheart `dev-docs/03-write-logic.md`
/// "Copy plans".
public enum PlanAction: String, Sendable, Codable {
    /// Copy to `<destination root>/<targetFolder>/<card-relative path>`.
    case copy
    /// Register only; never copied (and never "missing").
    case skip
    /// Hash where it is, no copy — becomes a task only in `.index` jobs.
    case inPlace = "in_place"
}

public struct PlanDecision: Sendable, Equatable {
    public var action: PlanAction
    /// Folder under each destination root, relative, `/`-separated; `nil` or
    /// empty = the root itself. The file's card-relative path is kept under
    /// it, so a clip's folder structure never changes.
    public var targetFolder: String?

    public init(action: PlanAction, targetFolder: String? = nil) {
        self.action = action
        self.targetFolder = targetFolder.flatMap { $0.isEmpty ? nil : $0 }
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
