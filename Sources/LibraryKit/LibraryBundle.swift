import Foundation
import GRDB

/// A library bundle: a `Name.offloadlib/` directory containing `library.sqlite`
/// (a GRDB `DatabasePool`, WAL mode) and a `thumbnails/` folder.
public struct LibraryBundle: Sendable {
    /// The GRDB connection pool to the bundle's `library.sqlite`.
    public let dbPool: DatabasePool

    /// The bundle's directory URL (the `Name.offloadlib/` folder).
    public let bundleURL: URL

    /// The bundle's `thumbnails/` folder.
    public let thumbnailsURL: URL

    /// The bundle's name — the folder name without the `.offloadlib` extension.
    public let name: String

    /// The fixed id of the root folder, always present in every library.
    public static let rootFolderID = "root"

    private init(dbPool: DatabasePool, bundleURL: URL, thumbnailsURL: URL, name: String) {
        self.dbPool = dbPool
        self.bundleURL = bundleURL
        self.thumbnailsURL = thumbnailsURL
        self.name = name
    }

    /// Creates a brand new library bundle at `url`: the bundle directory, its
    /// `thumbnails/` subfolder, an empty database with all migrations applied,
    /// and the root folder row.
    public static func create(at url: URL) throws -> LibraryBundle {
        let fm = FileManager.default

        if fm.fileExists(atPath: url.path) {
            throw LibraryError.bundleAlreadyExists(url)
        }

        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        let thumbnailsURL = url.appendingPathComponent("thumbnails", isDirectory: true)
        try fm.createDirectory(at: thumbnailsURL, withIntermediateDirectories: true)

        let dbURL = url.appendingPathComponent("library.sqlite", isDirectory: false)
        let dbPool = try DatabasePool(path: dbURL.path)

        try Migrations.makeMigrator().migrate(dbPool)

        try dbPool.write { db in
            if try FolderRecord.filter(key: rootFolderID).fetchOne(db) == nil {
                try FolderRecord(id: rootFolderID, parentId: nil, name: "Library", sortOrder: 0).insert(db)
            }
        }

        return LibraryBundle(
            dbPool: dbPool,
            bundleURL: url,
            thumbnailsURL: thumbnailsURL,
            name: url.deletingPathExtension().lastPathComponent
        )
    }

    /// Opens an existing library bundle at `url`, running any pending migrations.
    public static func open(url: URL) throws -> LibraryBundle {
        let fm = FileManager.default

        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw LibraryError.bundleNotFound(url)
        }
        guard isDirectory.boolValue else {
            throw LibraryError.notADirectory(url)
        }

        let dbURL = url.appendingPathComponent("library.sqlite", isDirectory: false)
        guard fm.fileExists(atPath: dbURL.path) else {
            throw LibraryError.bundleNotFound(url)
        }

        let thumbnailsURL = url.appendingPathComponent("thumbnails", isDirectory: true)
        try fm.createDirectory(at: thumbnailsURL, withIntermediateDirectories: true)

        let dbPool = try DatabasePool(path: dbURL.path)
        try Migrations.makeMigrator().migrate(dbPool)

        return LibraryBundle(
            dbPool: dbPool,
            bundleURL: url,
            thumbnailsURL: thumbnailsURL,
            name: url.deletingPathExtension().lastPathComponent
        )
    }
}
