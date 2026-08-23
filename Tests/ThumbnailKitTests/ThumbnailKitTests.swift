import AVFoundation
import CoreGraphics
import CoreVideo
import GRDB
import ImageIO
import LibraryKit
import UniformTypeIdentifiers
import XCTest

@testable import ThumbnailKit

/// Milestone 8: `ThumbnailService` end to end — image and video happy paths
/// (thumbnail file + metadata fields), an unreadable source, and confirmation
/// that non-image/video rows are simply never picked up by the drain loop.
final class ThumbnailKitTests: XCTestCase {
    private enum TestFixtureError: Error {
        case contextCreationFailed
        case imageCreationFailed
        case destinationCreationFailed
        case finalizeFailed
        case pixelBufferPoolUnavailable
    }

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

    /// Registers a minimal `asset` row rooted at `originPath` — enough for
    /// `ThumbnailService` to resolve a file's source path as `originPath` +
    /// `relativePath`, mirroring how `CopyEngine.createJob` registers a real one.
    private func insertAsset(originPath: String, in bundle: LibraryBundle) throws -> String {
        let assetId = UUID().uuidString
        try bundle.dbPool.write { db in
            try AssetRecord(
                id: assetId,
                folderId: LibraryBundle.rootFolderID,
                name: "Test Asset",
                kind: .folder,
                originPath: originPath,
                registeredAt: Date(),
                registrationMode: .offload
            ).insert(db)
        }
        return assetId
    }

    private func insertFile(
        assetId: String,
        relativePath: String,
        mediaKind: MediaKind,
        thumbState: ThumbState,
        sizeBytes: Int64,
        in bundle: LibraryBundle
    ) throws -> String {
        let fileId = UUID().uuidString
        let url = URL(fileURLWithPath: relativePath)
        try bundle.dbPool.write { db in
            try FileRecord(
                id: fileId,
                assetId: assetId,
                relativePath: relativePath,
                fileName: url.lastPathComponent,
                ext: url.pathExtension,
                sizeBytes: sizeBytes,
                mediaKind: mediaKind,
                thumbState: thumbState
            ).insert(db)
        }
        return fileId
    }

    private func fetchFile(_ fileId: String, in bundle: LibraryBundle) async throws -> FileRecord? {
        try await bundle.dbPool.read { db in try FileRecord.fetchOne(db, key: fileId) }
    }

    /// Polls (rather than waiting on a notification `ThumbnailService` doesn't
    /// offer — it has no "done" signal beyond the DB row itself) until `fileId`
    /// reaches a terminal `thumbState` (`done`/`failed`), or fails the test if
    /// `timeout` elapses first.
    private func waitForTerminalThumbState(
        fileId: String, in bundle: LibraryBundle, timeout: TimeInterval = 20
    ) async throws -> ThumbState {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let file = try await fetchFile(fileId, in: bundle),
               file.thumbState == .done || file.thumbState == .failed {
                return file.thumbState
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("thumbState for \(fileId) never reached done/failed within \(timeout)s")
        return .pending
    }

    // MARK: - Test image/video fixtures

    /// A tiny solid-color PNG, `size`x`size` pixels.
    private static func makeTestPNG(at url: URL, size: Int = 64) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw TestFixtureError.contextCreationFailed }

        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))

        guard let cgImage = context.makeImage() else { throw TestFixtureError.imageCreationFailed }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else { throw TestFixtureError.destinationCreationFailed }

        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { throw TestFixtureError.finalizeFailed }
    }

    /// A tiny H.264 `.mp4`, `frameCount` solid-gray frames at `fps` frames/sec
    /// (so ~`frameCount`/`fps` seconds long) — small and fast, per the
    /// milestone's "keep fixtures tiny/fast" instruction.
    private static func makeTestVideo(
        at url: URL, width: Int = 64, height: Int = 64, fps: Int32 = 5, frameCount: Int = 5
    ) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let outputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        input.expectsMediaDataInRealTime = false

        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input, sourcePixelBufferAttributes: pixelBufferAttributes
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        var writeError: Error?
        let writingDone = DispatchSemaphore(value: 0)
        var frameIndex = 0
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "ThumbnailKitTests.videoWriter")) {
            while input.isReadyForMoreMediaData {
                if frameIndex >= frameCount {
                    input.markAsFinished()
                    writingDone.signal()
                    return
                }
                guard let pool = adaptor.pixelBufferPool else {
                    writeError = TestFixtureError.pixelBufferPoolUnavailable
                    input.markAsFinished()
                    writingDone.signal()
                    return
                }
                var pixelBufferOut: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBufferOut)
                guard let pixelBuffer = pixelBufferOut else { continue }

                CVPixelBufferLockBaseAddress(pixelBuffer, [])
                if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                    memset(base, 128, CVPixelBufferGetDataSize(pixelBuffer))
                }
                CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

                let time = CMTime(value: CMTimeValue(frameIndex), timescale: fps)
                adaptor.append(pixelBuffer, withPresentationTime: time)
                frameIndex += 1
            }
        }
        writingDone.wait()

        let finishDone = DispatchSemaphore(value: 0)
        writer.finishWriting { finishDone.signal() }
        finishDone.wait()

        if let writeError { throw writeError }
    }

    // MARK: 1. Image

    func testImageFileGetsHEICThumbnailAndResolution() async throws {
        let tempDir = try makeTempDir()
        let imageURL = tempDir.appendingPathComponent("photo.png")
        try Self.makeTestPNG(at: imageURL, size: 64)

        let bundle = try makeBundle()
        let assetId = try insertAsset(originPath: tempDir.path, in: bundle)
        let fileId = try insertFile(
            assetId: assetId, relativePath: "photo.png", mediaKind: .image,
            thumbState: .pending, sizeBytes: 100, in: bundle
        )

        let service = ThumbnailService(dbPool: bundle.dbPool, thumbnailsURL: bundle.thumbnailsURL)
        await service.start()
        let finalState = try await waitForTerminalThumbState(fileId: fileId, in: bundle)
        await service.stop()

        XCTAssertEqual(finalState, .done)
        let heicURL = bundle.thumbnailsURL.appendingPathComponent("\(fileId).heic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: heicURL.path))

        let file = try await fetchFile(fileId, in: bundle)
        XCTAssertEqual(file?.resolution, "64x64")
    }

    // MARK: 2. Video

    func testVideoFileGetsThumbnailAndMetadata() async throws {
        let tempDir = try makeTempDir()
        let videoURL = tempDir.appendingPathComponent("clip.mp4")
        try Self.makeTestVideo(at: videoURL, width: 64, height: 64, fps: 5, frameCount: 5)

        let bundle = try makeBundle()
        let assetId = try insertAsset(originPath: tempDir.path, in: bundle)
        let fileId = try insertFile(
            assetId: assetId, relativePath: "clip.mp4", mediaKind: .video,
            thumbState: .pending, sizeBytes: 1000, in: bundle
        )

        let service = ThumbnailService(dbPool: bundle.dbPool, thumbnailsURL: bundle.thumbnailsURL)
        await service.start()
        let finalState = try await waitForTerminalThumbState(fileId: fileId, in: bundle, timeout: 30)
        await service.stop()

        XCTAssertEqual(finalState, .done)
        let heicURL = bundle.thumbnailsURL.appendingPathComponent("\(fileId).heic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: heicURL.path))

        let file = try await fetchFile(fileId, in: bundle)
        XCTAssertEqual(file?.resolution, "64x64")
        let duration = try XCTUnwrap(file?.durationSec)
        // ~5 frames at 5fps ≈ 1s; generous bounds to avoid flakiness over the
        // exact rounding AVFoundation applies to a hand-built asset.
        XCTAssertGreaterThan(duration, 0)
        XCTAssertLessThan(duration, 5)
    }

    // MARK: 3. Unreadable source

    func testUnreadableSourceFileIsMarkedFailed() async throws {
        let tempDir = try makeTempDir()
        // Deliberately never written — `photo.png` doesn't exist under this asset's
        // originPath.
        let bundle = try makeBundle()
        let assetId = try insertAsset(originPath: tempDir.path, in: bundle)
        let fileId = try insertFile(
            assetId: assetId, relativePath: "missing.mov", mediaKind: .video,
            thumbState: .pending, sizeBytes: 100, in: bundle
        )

        let service = ThumbnailService(dbPool: bundle.dbPool, thumbnailsURL: bundle.thumbnailsURL)
        await service.start()
        let finalState = try await waitForTerminalThumbState(fileId: fileId, in: bundle)
        await service.stop()

        XCTAssertEqual(finalState, .failed)
        let heicURL = bundle.thumbnailsURL.appendingPathComponent("\(fileId).heic")
        XCTAssertFalse(FileManager.default.fileExists(atPath: heicURL.path))
    }

    // MARK: 4. Audio/other rows are never picked up

    func testAudioFileIsNeverProcessed() async throws {
        let tempDir = try makeTempDir()
        let audioURL = tempDir.appendingPathComponent("track.wav")
        try Data([0, 1, 2, 3]).write(to: audioURL)

        let bundle = try makeBundle()
        let assetId = try insertAsset(originPath: tempDir.path, in: bundle)
        // Mirrors what `CopyEngine.createJob` actually writes for an audio file:
        // `unsupported` from the start, never `pending` — see
        // `CopyEngine.initialThumbState`.
        let fileId = try insertFile(
            assetId: assetId, relativePath: "track.wav", mediaKind: .audio,
            thumbState: .unsupported, sizeBytes: 4, in: bundle
        )

        let service = ThumbnailService(dbPool: bundle.dbPool, thumbnailsURL: bundle.thumbnailsURL)
        await service.start()
        try await Task.sleep(nanoseconds: 500_000_000) // a couple of drain-loop passes
        await service.stop()

        let file = try await fetchFile(fileId, in: bundle)
        XCTAssertEqual(file?.thumbState, .unsupported, "an `unsupported` row must never be touched by the drain loop")
        let heicURL = bundle.thumbnailsURL.appendingPathComponent("\(fileId).heic")
        XCTAssertFalse(FileManager.default.fileExists(atPath: heicURL.path))
    }
}
