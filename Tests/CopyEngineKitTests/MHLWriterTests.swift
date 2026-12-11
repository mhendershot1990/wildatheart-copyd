import XCTest
import GRDB
import LibraryKit
@testable import CopyEngineKit

/// M5: the ASC-MHL manifest writer (`MHLWriter`) and its integration into
/// `CopyEngine`'s job-completion path.
final class MHLWriterTests: XCTestCase {
    // MARK: - Fixtures / helpers

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeBundle() throws -> LibraryBundle {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("offloadlib")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try LibraryBundle.create(at: url)
    }

    private func job(_ jobId: String, in bundle: LibraryBundle) throws -> CopyJobRecord? {
        try bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
    }

    private func tasks(for jobId: String, in bundle: LibraryBundle) throws -> [CopyTaskRecord] {
        try bundle.dbPool.read { db in
            try CopyTaskRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }
    }

    private func ascmhlFiles(under root: URL, extension ext: String) -> [URL] {
        let ascmhlDir = root.appendingPathComponent("ascmhl", isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(at: ascmhlDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return contents.filter { $0.pathExtension == ext }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func recomputedXXH64(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let hasher = StreamingXXH64()
        hasher.update(data)
        return hasher.hexDigest
    }

    /// V2-M4: the real ascmhl chain format (root `ascmhldirectory`) links
    /// generations by whole-file C4 id, not xxh64 — see `MHLWriter`'s doc.
    private func recomputedC4(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let hasher = StreamingC4()
        hasher.update(data)
        return hasher.finalizeC4()
    }

    // MARK: 1. Unit — structure

    func testWriteGenerationProducesExpectedStructure() throws {
        let destRoot = try makeTempDir().appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)

        let hashDate = Date()
        let entries = [
            MHLEntry(relativePath: "A001/clip0002.mov", sizeBytes: 222, xxh64: "1111111111111111", hashDate: hashDate),
            MHLEntry(relativePath: "A001/clip0001.mov", sizeBytes: 111, xxh64: "2222222222222222", hashDate: hashDate),
            MHLEntry(relativePath: "notes.xml", sizeBytes: 8, xxh64: "3333333333333333", hashDate: hashDate),
        ]
        let creatorInfo = MHLCreatorInfo(
            toolName: AppInfo.appName,
            toolVersion: MHLWriter.toolVersion,
            hostname: "test-host.local",
            creationDate: hashDate
        )

        let generationURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: entries, creatorInfo: creatorInfo)

        XCTAssertTrue(FileManager.default.fileExists(atPath: generationURL.path))
        XCTAssertEqual(generationURL.deletingLastPathComponent().lastPathComponent, "ascmhl")
        let name = generationURL.lastPathComponent
        XCTAssertTrue(name.hasPrefix("0001_Backup_"), "unexpected generation filename: \(name)")
        XCTAssertTrue(name.hasSuffix(".mhl"))

        let data = try Data(contentsOf: generationURL)
        let document = try XMLDocument(data: data, options: [])
        guard let root = document.rootElement() else { return XCTFail("no root element") }

        XCTAssertEqual(root.name, "hashlist")
        XCTAssertEqual(root.attribute(forName: "version")?.stringValue, "2.0")
        // Foundation's XML parser treats a reparsed `xmlns` attribute as a real
        // namespace declaration rather than a plain attribute node — `uri` (or
        // `namespaces`) is how a round-tripped document exposes it, even though
        // the writer added it as a plain attribute before serializing.
        XCTAssertEqual(root.uri, "urn:ASC:MHL:v2.0")

        guard let creatorInfoElement = root.elements(forName: "creatorinfo").first else {
            return XCTFail("missing creatorinfo")
        }
        XCTAssertNotNil(creatorInfoElement.elements(forName: "creationdate").first?.stringValue)
        XCTAssertEqual(creatorInfoElement.elements(forName: "hostname").first?.stringValue, "test-host.local")
        let toolElement = creatorInfoElement.elements(forName: "tool").first
        XCTAssertEqual(toolElement?.stringValue, "Offload")
        XCTAssertEqual(toolElement?.attribute(forName: "version")?.stringValue, "0.1")

        guard let hashesElement = root.elements(forName: "hashes").first else {
            return XCTFail("missing hashes")
        }
        let hashElements = hashesElement.elements(forName: "hash")
        XCTAssertEqual(hashElements.count, 3)

        let expectedOrder = ["A001/clip0001.mov", "A001/clip0002.mov", "notes.xml"]
        let expectedByPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.relativePath, $0) })

        for (index, hashElement) in hashElements.enumerated() {
            guard let pathElement = hashElement.elements(forName: "path").first,
                  let xxh64Element = hashElement.elements(forName: "xxh64").first else {
                return XCTFail("hash element missing path/xxh64")
            }
            let path = pathElement.stringValue ?? ""
            XCTAssertEqual(path, expectedOrder[index], "hash entries must be sorted by relativePath")

            guard let expected = expectedByPath[path] else { return XCTFail("unexpected path \(path)") }
            XCTAssertEqual(pathElement.attribute(forName: "size")?.stringValue, String(expected.sizeBytes))
            XCTAssertEqual(xxh64Element.stringValue, expected.xxh64)
            XCTAssertEqual(xxh64Element.attribute(forName: "action")?.stringValue, "original")
            XCTAssertNotNil(xxh64Element.attribute(forName: "hashdate")?.stringValue)
        }
    }

    // MARK: 2. Unit — sequencing + chain

    /// V2-M4: a new/absent chain is always written in the real ascmhl spec
    /// format (`ascmhldirectory` root, C4-hashed generation entries) — see
    /// `MHLv2Tests` for the old-simplified-chain backward-compat case.
    func testTwoGenerationsSequenceAndChainCorrectly() throws {
        let destRoot = try makeTempDir().appendingPathComponent("Card", isDirectory: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        let creatorInfo = MHLCreatorInfo(toolName: AppInfo.appName, toolVersion: MHLWriter.toolVersion, hostname: "host", creationDate: Date())

        let firstEntries = [MHLEntry(relativePath: "a.mov", sizeBytes: 1, xxh64: "aaaaaaaaaaaaaaaa", hashDate: Date())]
        let firstURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: firstEntries, creatorInfo: creatorInfo)
        XCTAssertTrue(firstURL.lastPathComponent.hasPrefix("0001_Card_"))

        let secondEntries = [MHLEntry(relativePath: "b.mov", sizeBytes: 2, xxh64: "bbbbbbbbbbbbbbbb", hashDate: Date())]
        let secondURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: secondEntries, creatorInfo: creatorInfo)
        XCTAssertTrue(secondURL.lastPathComponent.hasPrefix("0002_Card_"))

        let chainURL = destRoot.appendingPathComponent("ascmhl/ascmhl_chain.xml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: chainURL.path))

        let chainDocument = try XMLDocument(data: try Data(contentsOf: chainURL), options: [])
        guard let chainRoot = chainDocument.rootElement() else { return XCTFail("no chain root") }
        XCTAssertEqual(chainRoot.name, "ascmhldirectory")
        XCTAssertEqual(chainRoot.uri, "urn:ASC:MHL:DIRECTORY:v2.0")
        let hashlistElements = chainRoot.elements(forName: "hashlist")
        XCTAssertEqual(hashlistElements.count, 2)

        let bySequence = Dictionary(uniqueKeysWithValues: hashlistElements.compactMap { element -> (Int, XMLElement)? in
            guard let seqString = element.attribute(forName: "sequencenr")?.stringValue, let seq = Int(seqString) else { return nil }
            return (seq, element)
        })

        guard let first = bySequence[1], let second = bySequence[2] else {
            return XCTFail("expected sequencenr 1 and 2, got \(bySequence.keys.sorted())")
        }

        XCTAssertEqual(first.elements(forName: "path").first?.stringValue, firstURL.lastPathComponent)
        XCTAssertEqual(second.elements(forName: "path").first?.stringValue, secondURL.lastPathComponent)

        let expectedFirstHash = try recomputedC4(of: firstURL)
        let expectedSecondHash = try recomputedC4(of: secondURL)
        XCTAssertEqual(first.elements(forName: "c4").first?.stringValue, expectedFirstHash)
        XCTAssertEqual(second.elements(forName: "c4").first?.stringValue, expectedSecondHash)
    }

    // MARK: 3. Integration — offload job writes manifests; index mode does not

    func testCompletedOffloadJobWritesMHLAtEachDestination() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1, dest2],
            label: "mhl-integration",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)
        // MHL writing happens after the job row is already committed as
        // `.completed` (manifest writing is best-effort metadata layered on top of
        // the copy, per the milestone), so `awaitJob` alone can race ahead of it.
        // `waitUntilIdle` waits for the whole `runJob` call — including the MHL
        // write — to actually return.
        await engine.waitUntilIdle()

        guard let finishedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertNil(finishedJob.errorSummary, "a clean MHL write must not add an errorSummary note")

        let allTasks = try tasks(for: jobId, in: bundle)
        let expectedByPath = Dictionary(uniqueKeysWithValues: allTasks.map { ($0.relativePath, $0) })

        for dest in [dest1, dest2] {
            let mhlFiles = ascmhlFiles(under: dest, extension: "mhl")
            XCTAssertEqual(mhlFiles.count, 1, "expected exactly one generation file at \(dest.path)")
            guard let mhlURL = mhlFiles.first else { continue }
            XCTAssertTrue(mhlURL.lastPathComponent.hasPrefix("0001_"))

            let document = try XMLDocument(data: try Data(contentsOf: mhlURL), options: [])
            guard let root = document.rootElement() else { return XCTFail("no root") }
            let hashElements = root.elements(forName: "hashes").first?.elements(forName: "hash") ?? []
            XCTAssertEqual(hashElements.count, layout.mediaRelativePaths.count)

            for hashElement in hashElements {
                guard let pathElement = hashElement.elements(forName: "path").first,
                      let xxh64Element = hashElement.elements(forName: "xxh64").first,
                      let path = pathElement.stringValue else {
                    return XCTFail("malformed hash entry")
                }
                guard let expectedTask = expectedByPath[path] else {
                    return XCTFail("unexpected relative path in manifest: \(path)")
                }
                XCTAssertEqual(xxh64Element.stringValue, expectedTask.sourceXXH64, "xxh64 mismatch for \(path)")
                XCTAssertEqual(pathElement.attribute(forName: "size")?.stringValue, String(expectedTask.sizeBytes))
            }

            // Chain file must be valid and reference this generation.
            let chainURL = dest.appendingPathComponent("ascmhl/ascmhl_chain.xml")
            let chainDocument = try XMLDocument(data: try Data(contentsOf: chainURL), options: [])
            let chainRoot = chainDocument.rootElement()
            XCTAssertEqual(chainRoot?.elements(forName: "hashlist").count, 1)
            XCTAssertEqual(
                chainRoot?.elements(forName: "hashlist").first?.elements(forName: "path").first?.stringValue,
                mhlURL.lastPathComponent
            )
        }
    }

    func testIndexModeJobWritesNoASCMHLFolder() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [],
            label: "mhl-index-mode",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .index
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)
        await engine.waitUntilIdle()

        // Index mode has no destinations, so there is nowhere an ascmhl folder
        // could even be written — the source tree itself must stay untouched.
        let sourceAscmhl = layout.rootURL.appendingPathComponent("ascmhl", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceAscmhl.path))
    }

    // MARK: 4. Failed job: MHL still written at whichever destination came through clean

    /// V2-M5 per-destination independence: only ONE destination (`dest2`) has
    /// a corrupted file, so every task fails overall (a task is `.done` only
    /// once ALL its destinations verify) — but `dest1`, which never had
    /// anything go wrong, still settles `copyDestination.status == .completed`
    /// and gets its own MHL manifest, even though the job as a whole lands on
    /// `.failed`. `dest2` never verified everything: it stays `.failed`, and
    /// (wah-copyd) its manifest lists only the files it did verify.
    func testFailedJobStillWritesMHLAtWhicheverDestinationCameThroughClean() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)

        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let corruptedRelativePath = "A001/CLIP/clip0.mov"
        let corruptedAbsolutePath = dest2.appendingPathComponent(corruptedRelativePath).path

        let bundle = try makeBundle()
        let hook: @Sendable (URL) -> Void = { fileURL in
            guard fileURL.path == corruptedAbsolutePath else { return }
            guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
            defer { try? handle.close() }
            try? handle.seek(toOffset: 0)
            handle.write(Data([0xFF]))
        }
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(preVerifyHook: hook))

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1, dest2],
            label: "mhl-failed-job",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .failed)
        await engine.waitUntilIdle()

        let destinationRows = try await bundle.dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }
        guard let dest1Row = destinationRows.first(where: { $0.rootPath == dest1.path }),
              let dest2Row = destinationRows.first(where: { $0.rootPath == dest2.path }) else {
            return XCTFail("missing destination rows")
        }
        XCTAssertEqual(dest1Row.status, .completed)
        XCTAssertEqual(dest2Row.status, .failed)

        XCTAssertFalse(
            ascmhlFiles(under: dest1, extension: "mhl").isEmpty,
            "the destination that came through clean must still get an MHL manifest, even inside a `.failed` job"
        )
        // wah-copyd: `dest2` stays `.failed` but still gets a generation for
        // the files it DID verify — every file except the corrupted one.
        let dest2Generation = try MHLReader.readLatestGeneration(ascmhlFolder: dest2.appendingPathComponent("ascmhl"))
        let dest1Generation = try MHLReader.readLatestGeneration(ascmhlFolder: dest1.appendingPathComponent("ascmhl"))
        let dest2Paths = Set(dest2Generation.entries.map(\.relativePath))
        XCTAssertFalse(dest2Paths.contains(corruptedRelativePath), "the failed file is never listed")
        XCTAssertEqual(
            dest2Paths, Set(dest1Generation.entries.map(\.relativePath)).subtracting([corruptedRelativePath]),
            "the failed destination's generation lists exactly its verified files"
        )
    }
}
