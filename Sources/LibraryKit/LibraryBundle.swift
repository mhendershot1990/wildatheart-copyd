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

    /// The schema compatibility level this binary can read (see the rules at
    /// the top of `Migrations.swift`).
    public static var schemaReaderLevel: Int { Migrations.readerLevel }

    /// The newest migration this binary knows.
    public static var latestKnownMigration: String { Migrations.makeMigrator().migrations.last ?? "" }

    /// Throws `LibraryError.storeNewerThanHelper` if a newer helper made the
    /// store unusable by this one. Opens the file read-only, so it never
    /// writes. A store without the marker (older than "v10") is compatible.
    static func checkCompatibility(dbPath: String) throws {
        var config = Configuration()
        config.readonly = true
        let queue = try DatabaseQueue(path: dbPath, configuration: config)
        defer { try? queue.close() }
        let migrator = Migrations.makeMigrator()
        let found: (level: Int, setBy: String, unknown: [String])? = try queue.read { db in
            guard try db.tableExists("schemaCompat"),
                  let row = try Row.fetchOne(db, sql: "SELECT minReaderLevel, setBy FROM schemaCompat WHERE id = 1")
            else { return nil }
            let known = Set(migrator.migrations)
            let unknown = try migrator.appliedIdentifiers(db).filter { !known.contains($0) }.sorted()
            return (row["minReaderLevel"], row["setBy"], unknown)
        }
        if let found, found.level > Migrations.readerLevel {
            throw LibraryError.storeNewerThanHelper(
                storeMinReaderLevel: found.level, setBy: found.setBy,
                helperReaderLevel: Migrations.readerLevel, unknownMigrations: found.unknown
            )
        }
    }

    /// Opens an existing library bundle at `url`, running any pending migrations.
    ///
    /// Throws `LibraryError.storeNewerThanHelper`, without modifying the
    /// bundle, if a newer helper migrated it in a way this binary can't use.
    /// Newer additive migrations are fine: GRDB skips migrations it doesn't
    /// know, and this binary ignores the extra tables and columns.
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

        // Before anything writes to the bundle: a store migrated by a newer
        // helper with a breaking change must be left exactly as it is.
        try checkCompatibility(dbPath: dbURL.path)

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
