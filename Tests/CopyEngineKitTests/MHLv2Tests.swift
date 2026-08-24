import XCTest
import GRDB
import LibraryKit
@testable import CopyEngineKit

/// V2-M4: the spec-format ASC-MHL chain (+ backward compat with the old
/// simplified chain), multi-algorithm generation elements with
/// original/verified actions, MHL v1 legacy export, `MHLReader`, and the
/// `.mhlVerify` job mode.
final class MHLv2Tests: XCTestCase {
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
            try CopyTaskRecord.filter(Column("jobId") == jobId).order(Column("relativePath")).fetchAll(db)
        }
    }

    private func recomputedC4(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let hasher = StreamingC4()
        hasher.update(data)
        return hasher.finalizeC4()
    }

    // MARK: 1. Chain round-trip (spec format, multi-algo generations)

    func testChainRoundTripAcrossTwoMultiAlgoGenerations() throws {
        let destRoot = try makeTempDir().appendingPathComponent("Reel1", isDirectory: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        let creatorInfo = MHLCreatorInfo(toolName: AppInfo.appName, toolVersion: MHLWriter.toolVersion, hostname: "host", creationDate: Date())

        let firstEntries = [
            MHLEntry(relativePath: "a.mov", sizeBytes: 1, hashes: [.xxh64: "aaaaaaaaaaaaaaaa", .md5: "1111111111111111111111111111"], hashDate: Date()),
        ]
        let firstURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: firstEntries, creatorInfo: creatorInfo)

        let secondEntries = [
            MHLEntry(relativePath: "a.mov", sizeBytes: 1, hashes: [.xxh64: "aaaaaaaaaaaaaaaa", .md5: "1111111111111111111111111111"], hashDate: Date()),
            MHLEntry(relativePath: "b.mov", sizeBytes: 2, hashes: [.xxh64: "bbbbbbbbbbbbbbbb", .md5: "2222222222222222222222222222"], hashDate: Date()),
        ]
        let secondURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: secondEntries, creatorInfo: creatorInfo)

        let chainURL = destRoot.appendingPathComponent("ascmhl/ascmhl_chain.xml")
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
            return XCTFail("expected sequencenr 1 and 2")
        }
        XCTAssertEqual(first.elements(forName: "path").first?.stringValue, firstURL.lastPathComponent)
        XCTAssertEqual(second.elements(forName: "path").first?.stringValue, secondURL.lastPathComponent)
        XCTAssertEqual(first.elements(forName: "c4").first?.stringValue, try recomputedC4(of: firstURL))
        XCTAssertEqual(second.elements(forName: "c4").first?.stringValue, try recomputedC4(of: secondURL))
    }

    // MARK: 2. Backward compat with the old simplified chain

    /// Seeds `ascmhl_chain.xml` with the pre-M4 simplified `hashchain`/`xxh64`
    /// root (as this app's own v1 could have left one), then writes a new
    /// generation — the append must stay in that old format so a v1-of-this-
    /// app library keeps working, per the milestone's explicit backward-
    /// compat requirement.
    func testAppendingIntoExistingOldSimplifiedChainStaysInOldFormat() throws {
        let destRoot = try makeTempDir().appendingPathComponent("OldLib", isDirectory: true)
        let ascmhlDir = destRoot.appendingPathComponent("ascmhl", isDirectory: true)
        try FileManager.default.createDirectory(at: ascmhlDir, withIntermediateDirectories: true)

        let oldChainXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashchain version="2.0" xmlns="urn:ASC:MHL:v2.0">
          <hashlist sequencenr="1">
            <path>0001_OldLib_2020-01-01_000000.mhl</path>
            <xxh64>0000000000000000</xxh64>
          </hashlist>
        </hashchain>
        """
        let chainURL = ascmhlDir.appendingPathComponent("ascmhl_chain.xml")
        try oldChainXML.write(to: chainURL, atomically: true, encoding: .utf8)
        // A prior generation file must exist too so `nextGenerationSequenceNumber`
        // doesn't collide with the sequence number the seeded chain claims.
        try Data().write(to: ascmhlDir.appendingPathComponent("0001_OldLib_2020-01-01_000000.mhl"))

        let creatorInfo = MHLCreatorInfo(toolName: AppInfo.appName, toolVersion: MHLWriter.toolVersion, hostname: "host", creationDate: Date())
        let entries = [MHLEntry(relativePath: "c.mov", sizeBytes: 3, xxh64: "cccccccccccccccc", hashDate: Date())]
        let newGenerationURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: entries, creatorInfo: creatorInfo)
        XCTAssertTrue(newGenerationURL.lastPathComponent.hasPrefix("0002_OldLib_"))

        let chainDocument = try XMLDocument(data: try Data(contentsOf: chainURL), options: [])
        guard let chainRoot = chainDocument.rootElement() else { return XCTFail("no chain root") }
        // Still the OLD simplified root — not the spec `ascmhldirectory`.
        XCTAssertEqual(chainRoot.name, "hashchain")
        XCTAssertEqual(chainRoot.uri, "urn:ASC:MHL:v2.0")

        let hashlistElements = chainRoot.elements(forName: "hashlist")
        XCTAssertEqual(hashlistElements.count, 2, "the seeded entry must be preserved, plus the newly appended one")
        guard let appended = hashlistElements.first(where: { $0.attribute(forName: "sequencenr")?.stringValue == "2" }) else {
            return XCTFail("no sequencenr 2 entry appended")
        }
        XCTAssertEqual(appended.elements(forName: "path").first?.stringValue, newGenerationURL.lastPathComponent)
        // Old format hashes the generation file with xxh64, not c4.
        XCTAssertNotNil(appended.elements(forName: "xxh64").first?.stringValue)
        XCTAssertTrue(appended.elements(forName: "c4").isEmpty)

        // And the file is still fully parseable — a v1-of-this-app reader
        // (which only ever understood the old format) keeps working.
        XCTAssertNoThrow(try XMLDocument(data: try Data(contentsOf: chainURL), options: []))
    }

    // MARK: 3. Generation multi-algo elements + original/verified actions

    func testGenerationRecordsEveryAlgorithmAndFlipsActionOnRepeatedPath() throws {
        let destRoot = try makeTempDir().appendingPathComponent("Multi", isDirectory: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        let creatorInfo = MHLCreatorInfo(toolName: AppInfo.appName, toolVersion: MHLWriter.toolVersion, hostname: "host", creationDate: Date())

        let firstEntries = [
            MHLEntry(
                relativePath: "clip.mov", sizeBytes: 10,
                hashes: [.xxh64: "1111111111111111", .md5: "22222222222222222222222222222222", .c4: "c4" + String(repeating: "1", count: 88)],
                hashDate: Date()
            ),
            MHLEntry(relativePath: "other.mov", sizeBytes: 5, xxh64: "3333333333333333", hashDate: Date()),
        ]
        let firstURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: firstEntries, creatorInfo: creatorInfo)

        let firstDoc = try XMLDocument(data: try Data(contentsOf: firstURL), options: [])
        let firstHashes = firstDoc.rootElement()!.elements(forName: "hashes").first!.elements(forName: "hash")
        guard let firstClipHash = firstHashes.first(where: { $0.elements(forName: "path").first?.stringValue == "clip.mov" }) else {
            return XCTFail("clip.mov entry missing from first generation")
        }
        XCTAssertEqual(firstClipHash.elements(forName: "xxh64").first?.stringValue, "1111111111111111")
        XCTAssertEqual(firstClipHash.elements(forName: "md5").first?.stringValue, "22222222222222222222222222222222")
        XCTAssertEqual(firstClipHash.elements(forName: "c4").first?.stringValue, "c4" + String(repeating: "1", count: 88))
        XCTAssertEqual(firstClipHash.elements(forName: "xxh64").first?.attribute(forName: "action")?.stringValue, "original")
        XCTAssertEqual(firstClipHash.elements(forName: "md5").first?.attribute(forName: "action")?.stringValue, "original")

        // Second generation re-lists "clip.mov" (re-verified) but not "other.mov".
        let secondEntries = [
            MHLEntry(
                relativePath: "clip.mov", sizeBytes: 10,
                hashes: [.xxh64: "1111111111111111", .md5: "22222222222222222222222222222222", .c4: "c4" + String(repeating: "1", count: 88)],
                hashDate: Date()
            ),
        ]
        let secondURL = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: secondEntries, creatorInfo: creatorInfo)
        let secondDoc = try XMLDocument(data: try Data(contentsOf: secondURL), options: [])
        let secondHashes = secondDoc.rootElement()!.elements(forName: "hashes").first!.elements(forName: "hash")
        guard let secondClipHash = secondHashes.first(where: { $0.elements(forName: "path").first?.stringValue == "clip.mov" }) else {
            return XCTFail("clip.mov entry missing from second generation")
        }
        XCTAssertEqual(secondClipHash.elements(forName: "xxh64").first?.attribute(forName: "action")?.stringValue, "verified")
        XCTAssertEqual(secondClipHash.elements(forName: "md5").first?.attribute(forName: "action")?.stringValue, "verified")

        // Confirm the FIRST generation's own copy is untouched (still "original").
        let firstClipHashReread = try XMLDocument(data: try Data(contentsOf: firstURL), options: [])
            .rootElement()!.elements(forName: "hashes").first!.elements(forName: "hash")
            .first { $0.elements(forName: "path").first?.stringValue == "clip.mov" }
        XCTAssertEqual(firstClipHashReread?.elements(forName: "xxh64").first?.attribute(forName: "action")?.stringValue, "original")
    }

    // MARK: 4. MHLReader

    func testMHLReaderRoundTripsOurOwnV2Generation() throws {
        let destRoot = try makeTempDir().appendingPathComponent("ReadBack", isDirectory: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        let creatorInfo = MHLCreatorInfo(toolName: AppInfo.appName, toolVersion: MHLWriter.toolVersion, hostname: "host", creationDate: Date())
        let hashes: [HashAlgorithm: String] = [.xxh64: "aaaaaaaaaaaaaaaa", .md5: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .sha1: "cccccccccccccccccccccccccccccccccccccc"]
        let entries = [MHLEntry(relativePath: "clip/a.mov", sizeBytes: 42, hashes: hashes, hashDate: Date())]
        _ = try MHLWriter.writeGeneration(destinationRoot: destRoot, entries: entries, creatorInfo: creatorInfo)

        let result = try MHLReader.readLatestGeneration(ascmhlFolder: destRoot.appendingPathComponent("ascmhl"))
        XCTAssertEqual(result.entries.count, 1)
        guard let readEntry = result.entries.first else { return XCTFail("no entry read back") }
        XCTAssertEqual(readEntry.relativePath, "clip/a.mov")
        XCTAssertEqual(readEntry.sizeBytes, 42)
        XCTAssertEqual(readEntry.hashes, hashes)
        XCTAssertEqual(result.toolName, AppInfo.appName)
    }

    /// Hand-crafted MHL v1 sample, based on the real reference-implementation
    /// fixture fetched from
    /// https://github.com/pomfort/mhl-tool/blob/master/tests/aux_files/mhl_verify_multiple/multiple.mhl
    /// (root `hashlist version="1.0"`, no namespace, bare `<hash>` elements
    /// directly under the root, `md5`/`sha1`/`xxhash64be` hash elements).
    func testMHLReaderParsesCraftedV1Sample() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="1.0">
          <creatorinfo>
            <name>Simon Wagner</name>
            <username>simon</username>
            <hostname>simon-rmacbook.local</hostname>
            <tool>mhl ver. 0.2.32</tool>
            <startdate>2016-04-18T14:46:45Z</startdate>
            <finishdate>2016-04-18T14:46:45Z</finishdate>
          </creatorinfo>
          <hash>
            <file>file0.txt</file>
            <size>555</size>
            <lastmodificationdate>2016-04-18T14:45:25Z</lastmodificationdate>
            <sha1>64b18391ceb254455bc3dfe1200cbfa134fa1a3f</sha1>
            <md5>91cae4eeb20d47ca70abbbf058a74e80</md5>
            <hashdate>2016-04-18T14:46:45Z</hashdate>
          </hash>
          <hash>
            <file>file1.txt</file>
            <size>305</size>
            <lastmodificationdate>2016-04-18T14:45:25Z</lastmodificationdate>
            <md5>91cae4eeb20d47ca70abbbf058a74e80</md5>
            <xxhash64be>5f22194572ae31c5</xxhash64be>
            <hashdate>2016-04-18T14:46:45Z</hashdate>
          </hash>
        </hashlist>
        """
        let url = try makeTempDir().appendingPathComponent("multiple.mhl")
        try xml.write(to: url, atomically: true, encoding: .utf8)

        let result = try MHLReader.read(fileAt: url)
        XCTAssertEqual(result.entries.count, 2)
        XCTAssertEqual(result.toolName, "mhl ver. 0.2.32")

        guard let file0 = result.entries.first(where: { $0.relativePath == "file0.txt" }) else {
            return XCTFail("file0.txt missing")
        }
        XCTAssertEqual(file0.sizeBytes, 555)
        XCTAssertEqual(file0.hashes[.sha1], "64b18391ceb254455bc3dfe1200cbfa134fa1a3f")
        XCTAssertEqual(file0.hashes[.md5], "91cae4eeb20d47ca70abbbf058a74e80")

        guard let file1 = result.entries.first(where: { $0.relativePath == "file1.txt" }) else {
            return XCTFail("file1.txt missing")
        }
        XCTAssertEqual(file1.sizeBytes, 305)
        XCTAssertEqual(file1.hashes[.md5], "91cae4eeb20d47ca70abbbf058a74e80")
        // `xxhash64be` is read into `.xxh64` (documented as a lossy,
        // byte-order-unaware read — see `MHLReader`'s doc).
        XCTAssertEqual(file1.hashes[.xxh64], "5f22194572ae31c5")
    }

    // MARK: 5. MHL v1 legacy export

    func testMHLLegacyWriterProducesExpectedV1Structure() throws {
        let hashDate = Date()
        let entries = [
            MHLEntry(
                relativePath: "b.mov", sizeBytes: 200,
                hashes: [.xxh64: "bbbbbbbbbbbbbbbb", .md5: "22222222222222222222222222222222", .c4: "c4" + String(repeating: "9", count: 88)],
                hashDate: hashDate
            ),
            MHLEntry(relativePath: "a.mov", sizeBytes: 100, xxh64: "aaaaaaaaaaaaaaaa", hashDate: hashDate),
        ]
        let creator = MHLCreatorInfo(toolName: AppInfo.appName, toolVersion: MHLWriter.toolVersion, hostname: "host.local", creationDate: hashDate)
        let url = try makeTempDir().appendingPathComponent("export.mhl")

        try MHLLegacyWriter.write(to: url, entries: entries, creator: creator)

        let document = try XMLDocument(data: try Data(contentsOf: url), options: [])
        guard let root = document.rootElement() else { return XCTFail("no root") }
        XCTAssertEqual(root.name, "hashlist")
        XCTAssertEqual(root.attribute(forName: "version")?.stringValue, "1.0")
        XCTAssertNil(root.uri, "MHL v1 files declare no XML namespace")

        guard let creatorInfo = root.elements(forName: "creatorinfo").first else { return XCTFail("missing creatorinfo") }
        XCTAssertEqual(creatorInfo.elements(forName: "hostname").first?.stringValue, "host.local")
        XCTAssertNotNil(creatorInfo.elements(forName: "startdate").first?.stringValue)
        XCTAssertNotNil(creatorInfo.elements(forName: "finishdate").first?.stringValue)

        let hashElements = root.elements(forName: "hash")
        XCTAssertEqual(hashElements.count, 2)
        // Sorted by relative path.
        XCTAssertEqual(hashElements.first?.elements(forName: "file").first?.stringValue, "a.mov")
        XCTAssertEqual(hashElements.last?.elements(forName: "file").first?.stringValue, "b.mov")

        guard let bEntry = hashElements.first(where: { $0.elements(forName: "file").first?.stringValue == "b.mov" }) else {
            return XCTFail("b.mov missing")
        }
        XCTAssertEqual(bEntry.elements(forName: "size").first?.stringValue, "200")
        XCTAssertEqual(bEntry.elements(forName: "xxhash64").first?.stringValue, "bbbbbbbbbbbbbbbb")
        XCTAssertEqual(bEntry.elements(forName: "md5").first?.stringValue, "22222222222222222222222222222222")
        // c4 has no v1 slot — must not appear under any element name.
        XCTAssertTrue(bEntry.elements(forName: "c4").isEmpty)
        XCTAssertNotNil(bEntry.elements(forName: "hashdate").first?.stringValue)
    }

    func testMHLLegacyWriterThrowsWhenNoEntryHasALegalHash() throws {
        let entries = [MHLEntry(relativePath: "x.mov", sizeBytes: 1, hashes: [.xxh3_64: "deadbeef", .c4: "c4" + String(repeating: "1", count: 88)], hashDate: Date())]
        let creator = MHLCreatorInfo(toolName: "Offload", toolVersion: "0.1", hostname: "h", creationDate: Date())
        let url = try makeTempDir().appendingPathComponent("empty.mhl")

        XCTAssertThrowsError(try MHLLegacyWriter.write(to: url, entries: entries, creator: creator)) { error in
            XCTAssertEqual(error as? MHLLegacyWriterError, .noLegalHashes)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: 6. `.mhlVerify` job mode

    func testMHLVerifyJobHappyPathAllTasksDone() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let offloadJobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "offload",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload, hashAlgos: [.xxh64, .md5]
        )
        try await engine.start(jobId: offloadJobId)
        let offloadFinalState = try await engine.awaitJob(jobId: offloadJobId)
        XCTAssertEqual(offloadFinalState, .completed)
        await engine.waitUntilIdle()

        let verifyJobId = try await engine.createMHLVerifyJob(manifestURL: dest, label: "verify1")
        try await engine.start(jobId: verifyJobId)
        let finalState = try await engine.awaitJob(jobId: verifyJobId)
        await engine.waitUntilIdle()

        XCTAssertEqual(finalState, .completed)
        guard let finishedJob = try job(verifyJobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(finishedJob.mode, .mhlVerify)
        XCTAssertNil(finishedJob.assetId)
        XCTAssertNil(finishedJob.errorSummary)

        let verifyTasks = try tasks(for: verifyJobId, in: bundle)
        XCTAssertEqual(verifyTasks.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(verifyTasks.allSatisfy { $0.state == .done })
    }

    func testMHLVerifyJobDetectsCorruptedFile() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let offloadJobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "offload",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: offloadJobId)
        let offloadFinalState = try await engine.awaitJob(jobId: offloadJobId)
        XCTAssertEqual(offloadFinalState, .completed)
        await engine.waitUntilIdle()

        let corruptedRelativePath = layout.mediaRelativePaths[0]
        let corruptedURL = dest.appendingPathComponent(corruptedRelativePath)
        guard let handle = try? FileHandle(forWritingTo: corruptedURL) else { return XCTFail("could not open dest file") }
        try handle.seek(toOffset: 0)
        handle.write(Data([0xFF, 0xFE, 0xFD]))
        try handle.close()

        let verifyJobId = try await engine.createMHLVerifyJob(manifestURL: dest, label: "verify-corrupt")
        try await engine.start(jobId: verifyJobId)
        let finalState = try await engine.awaitJob(jobId: verifyJobId)
        await engine.waitUntilIdle()

        XCTAssertEqual(finalState, .failed)
        let verifyTasks = try tasks(for: verifyJobId, in: bundle)
        guard let corruptedTask = verifyTasks.first(where: { $0.relativePath == corruptedRelativePath }) else {
            return XCTFail("corrupted task missing")
        }
        XCTAssertEqual(corruptedTask.state, .failed)
        XCTAssertEqual(corruptedTask.errorMessage, "hash mismatch (xxh64)")
        let otherTasks = verifyTasks.filter { $0.relativePath != corruptedRelativePath }
        XCTAssertTrue(otherTasks.allSatisfy { $0.state == .done })
    }

    func testMHLVerifyJobReportsMissingFile() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let offloadJobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "offload",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: offloadJobId)
        let offloadFinalState = try await engine.awaitJob(jobId: offloadJobId)
        XCTAssertEqual(offloadFinalState, .completed)
        await engine.waitUntilIdle()

        let missingRelativePath = layout.mediaRelativePaths[1]
        try FileManager.default.removeItem(at: dest.appendingPathComponent(missingRelativePath))

        let verifyJobId = try await engine.createMHLVerifyJob(manifestURL: dest, label: "verify-missing")
        try await engine.start(jobId: verifyJobId)
        let finalState = try await engine.awaitJob(jobId: verifyJobId)
        await engine.waitUntilIdle()

        XCTAssertEqual(finalState, .failed)
        let verifyTasks = try tasks(for: verifyJobId, in: bundle)
        guard let missingTask = verifyTasks.first(where: { $0.relativePath == missingRelativePath }) else {
            return XCTFail("missing task missing")
        }
        XCTAssertEqual(missingTask.state, .failed)
        XCTAssertEqual(missingTask.errorMessage, "missing")
        let otherTasks = verifyTasks.filter { $0.relativePath != missingRelativePath }
        XCTAssertTrue(otherTasks.allSatisfy { $0.state == .done })
    }

    func testMHLVerifyJobNotesExtrasButStillCompletes() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let offloadJobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "offload",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: offloadJobId)
        let offloadFinalState = try await engine.awaitJob(jobId: offloadJobId)
        XCTAssertEqual(offloadFinalState, .completed)
        await engine.waitUntilIdle()

        try Data("extra content".utf8).write(to: dest.appendingPathComponent("extra_not_in_manifest.txt"))

        let verifyJobId = try await engine.createMHLVerifyJob(manifestURL: dest, label: "verify-extras")
        try await engine.start(jobId: verifyJobId)
        let finalState = try await engine.awaitJob(jobId: verifyJobId)
        await engine.waitUntilIdle()

        XCTAssertEqual(finalState, .completed)
        guard let finishedJob = try job(verifyJobId, in: bundle) else { return XCTFail("job vanished") }
        guard let summary = finishedJob.errorSummary else { return XCTFail("expected an extras note in errorSummary") }
        XCTAssertTrue(summary.contains("extra_not_in_manifest.txt"), "unexpected errorSummary: \(summary)")
        XCTAssertTrue(summary.contains("not in manifest"), "unexpected errorSummary: \(summary)")

        let verifyTasks = try tasks(for: verifyJobId, in: bundle)
        XCTAssertTrue(verifyTasks.allSatisfy { $0.state == .done })
    }
}
