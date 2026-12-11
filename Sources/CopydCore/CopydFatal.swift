import Foundation
import LibraryKit

/// The `fatal` event the helper prints (then exits 1) when it can't start.
///
/// Codes:
/// - `store_newer_than_helper`: a newer helper migrated the library store
///   with a breaking change (typically after a rollback). The store is left
///   untouched; a newer helper can still open it.
/// - `state_unavailable`: the state directory or store couldn't be opened.
/// - `startup_failed`: crash recovery or queue restore failed.
public enum CopydFatal {
    public static func openFailed(home: CopydHome, error: Error) -> JSONObject {
        if case let LibraryError.storeNewerThanHelper(storeLevel, setBy, helperLevel, unknown) = error {
            return [
                "event": "fatal",
                "code": "store_newer_than_helper",
                "message": "the library store at \(home.libraryURL.path) needs a helper that reads schema level "
                    + "\(storeLevel) (set by migration \(setBy)); this wah-copyd \(CopydVersion.current) reads "
                    + "level \(helperLevel) (newest migration it knows: \(LibraryBundle.latestKnownMigration)). "
                    + "The store was not modified; run a newer wah-copyd.",
                "storeMinReaderLevel": storeLevel,
                "helperReaderLevel": helperLevel,
                "helperVersion": CopydVersion.current,
                "setBy": setBy,
                "unknownMigrations": unknown,
                "library": home.libraryURL.path,
            ]
        }
        return [
            "event": "fatal", "code": "state_unavailable",
            "message": "cannot open state at \(home.root.path): \(error)",
        ]
    }

    public static func startupFailed(error: Error) -> JSONObject {
        ["event": "fatal", "code": "startup_failed", "message": "startup failed: \(error)"]
    }
}
