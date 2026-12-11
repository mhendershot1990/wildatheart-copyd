import Foundation

/// Errors thrown by `LibraryKit` when working with a library bundle or its contents.
public enum LibraryError: Error, Equatable, Sendable {
    /// The bundle directory (or its `library.sqlite`) does not exist at the given URL.
    case bundleNotFound(URL)

    /// A bundle already exists at the given URL.
    case bundleAlreadyExists(URL)

    /// The given URL exists but is not a directory (so it cannot be a bundle).
    case notADirectory(URL)

    /// A folder cannot be deleted because it still contains subfolders or assets.
    case folderNotEmpty(id: String)

    /// The root folder can never be deleted.
    case cannotDeleteRoot

    /// No folder, asset, or file exists with the given id.
    case notFound(id: String)

    /// A newer helper migrated the store with a breaking change (its
    /// `schemaCompat.minReaderLevel` is above this binary's reader level).
    /// The store was not modified. `unknownMigrations` are the applied
    /// migrations this binary doesn't know.
    case storeNewerThanHelper(
        storeMinReaderLevel: Int, setBy: String, helperReaderLevel: Int, unknownMigrations: [String]
    )
}
