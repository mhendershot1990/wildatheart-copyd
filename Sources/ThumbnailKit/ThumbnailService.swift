import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import GRDB
import ImageIO
import LibraryKit
import UniformTypeIdentifiers

/// Generates thumbnails (and, for video, a handful of cheap metadata fields) for
/// every `file` row left `pending` by `CopyEngine.createJob` — video/image files
/// only; audio/sidecar/other rows are registered `unsupported` and never reach
/// this service (see `CopyEngine.initialThumbState`).
///
/// Design note: rather than a separate `assetRootProvider` closure, this simply
/// reads the file's parent `asset` row itself (it already holds `dbPool`) to get
/// `originPath`, then joins it with the file's `relativePath` — the simplest
/// correct way to resolve "where do I actually read bytes from" without asking
/// the caller to plumb through a second lookup function.
public actor ThumbnailService {
    private let dbPool: DatabasePool
    private let thumbnailsURL: URL

    /// The background drain loop's `Task`, present only while `start()` has been
    /// called and `stop()` hasn't cancelled it yet.
    private var loopTask: Task<Void, Never>?

    /// Set by `kick()`, consumed by the idle-wait between drain passes. See
    /// `idleWait` for why a plain flag (checked every 200ms) is "simplest correct"
    /// here rather than a continuation registry.
    private var kickRequested = false

    public init(dbPool: DatabasePool, thumbnailsURL: URL) {
        self.dbPool = dbPool
        self.thumbnailsURL = thumbnailsURL
    }

    // MARK: - Lifecycle

    /// Starts the background drain loop if one isn't already running. No-op if
    /// already started.
    public func start() {
        guard loopTask == nil else { return }
        loopTask = Task { await self.driveLoop() }
    }

    /// Cancels the drain loop. Safe to call even if never started.
    public func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    /// Wakes an idling drain loop immediately instead of waiting out its ~3s
    /// poll — called by the app right after registering new files (`createJob`)
    /// so thumbnails for a freshly-offloaded card start appearing without a
    /// multi-second delay. Cheap (a single flag write) and, combined with the
    /// unconditional poll `idleWait` always does as a backstop, self-healing if
    /// a kick is ever missed or arrives while a batch is already in flight.
    public func kick() {
        kickRequested = true
    }

    /// Repeatedly drains pending work; once a pass finds nothing to do, idles
    /// (see `idleWait`) before trying again. Runs until `stop()` cancels it.
    private func driveLoop() async {
        while !Task.isCancelled {
            let didWork = await Self.processBatch(dbPool: dbPool, thumbnailsURL: thumbnailsURL)
            if Task.isCancelled { return }
            if !didWork {
                await idleWait()
            }
        }
    }

    /// Idle-poll every ~3s (15 * 200ms), but wake early if `kick()` was called
    /// meanwhile — the milestone asked for both "cheap and responsive" without
    /// picking one, so this does both: a plain flag checked on a short interval
    /// is far simpler than a continuation/AsyncStream signal and still wakes
    /// within 200ms of a kick in practice.
    private func idleWait() async {
        for _ in 0..<15 {
            if kickRequested {
                kickRequested = false
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        kickRequested = false
    }

    // MARK: - Batch draining (off-actor, like `CopyEngine.runTask`)

    /// Fetches up to 8 `pending` file rows and processes at most 2 of them
    /// concurrently. Returns `false` (nothing to do) once no `pending` rows
    /// remain, which is `driveLoop`'s signal to idle. A `static` function closing
    /// only over `Sendable` values — same reasoning as `CopyEngine.runTask`: it
    /// lets the `TaskGroup` below actually run concurrently instead of being
    /// serialized onto this actor's executor.
    private static func processBatch(dbPool: DatabasePool, thumbnailsURL: URL) async -> Bool {
        let pending = (try? await dbPool.read { db in
            try FileRecord
                .filter(Column("thumbState") == ThumbState.pending.rawValue)
                .order(Column("id"))
                .limit(8)
                .fetchAll(db)
        }) ?? []
        guard !pending.isEmpty else { return false }

        await withTaskGroup(of: Void.self) { group in
            var iterator = pending.makeIterator()
            var inFlight = 0

            func startNext() {
                guard let file = iterator.next() else { return }
                inFlight += 1
                group.addTask {
                    await Self.process(file: file, dbPool: dbPool, thumbnailsURL: thumbnailsURL)
                }
            }

            for _ in 0..<2 { startNext() }
            while inFlight > 0 {
                await group.next()
                inFlight -= 1
                startNext()
            }
        }
        return true
    }

    /// Resolves `file`'s readable source path (its parent asset's `originPath` +
    /// its own `relativePath`) and dispatches to the video/image/unsupported
    /// path. A file whose parent asset has since been deleted is treated the
    /// same as an unreadable source: `failed`.
    private static func process(file: FileRecord, dbPool: DatabasePool, thumbnailsURL: URL) async {
        guard let asset = try? await dbPool.read({ db in try AssetRecord.fetchOne(db, key: file.assetId) }) else {
            await markFailed(fileId: file.id, dbPool: dbPool)
            return
        }
        let sourceURL = URL(fileURLWithPath: asset.originPath).appendingPathComponent(file.relativePath)

        switch file.mediaKind {
        case .video:
            await processVideo(fileId: file.id, sourceURL: sourceURL, thumbnailsURL: thumbnailsURL, dbPool: dbPool)
        case .image:
            await processImage(fileId: file.id, sourceURL: sourceURL, thumbnailsURL: thumbnailsURL, dbPool: dbPool)
        case .audio, .sidecar, .other:
            // Defensive only: `CopyEngine.createJob` never leaves these `pending`
            // in the first place (they're registered `unsupported` up front), so
            // this branch shouldn't normally be reached.
            try? await dbPool.write { db in
                guard var f = try FileRecord.fetchOne(db, key: file.id) else { return }
                f.thumbState = .unsupported
                try f.update(db)
            }
        }
    }

    // MARK: - Video

    private static func processVideo(
        fileId: String, sourceURL: URL, thumbnailsURL: URL, dbPool: DatabasePool
    ) async {
        guard FileManager.default.isReadableFile(atPath: sourceURL.path) else {
            await markFailed(fileId: fileId, dbPool: dbPool)
            return
        }

        let avAsset = AVURLAsset(url: sourceURL)
        do {
            let cmDuration = try await avAsset.load(.duration)
            let durationSeconds: Double? = cmDuration.isNumeric ? CMTimeGetSeconds(cmDuration) : nil

            var codec: String?
            var resolution: String?
            if let track = try await avAsset.loadTracks(withMediaType: .video).first {
                let naturalSize = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let transformed = naturalSize.applying(transform)
                let width = Int(abs(transformed.width).rounded())
                let height = Int(abs(transformed.height).rounded())
                if width > 0, height > 0 {
                    resolution = "\(width)x\(height)"
                }
                if let formatDescription = try await track.load(.formatDescriptions).first {
                    codec = fourCCString(CMFormatDescriptionGetMediaSubType(formatDescription))
                }
            }

            let timecode = await extractTimecode(asset: avAsset)

            let generator = AVAssetImageGenerator(asset: avAsset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 512, height: 512)
            let targetSeconds = (durationSeconds ?? 0) * 0.1
            let time = CMTime(seconds: targetSeconds, preferredTimescale: 600)
            let cgImage = try await generator.image(at: time).image

            guard writeHEIC(cgImage, fileId: fileId, thumbnailsURL: thumbnailsURL) else {
                await markFailed(fileId: fileId, dbPool: dbPool)
                return
            }

            // Rebind as `let` before the closure below: a `var` mutated earlier
            // in this `async` function but merely *read* here would still trip
            // Swift 6's "captured var in concurrently-executing code" check (the
            // db closure runs off this task), even though all mutation is long
            // finished by this point.
            let finalCodec = codec
            let finalResolution = resolution
            try? await dbPool.write { db in
                guard var f = try FileRecord.fetchOne(db, key: fileId) else { return }
                f.thumbState = .done
                f.durationSec = durationSeconds
                f.codec = finalCodec
                f.resolution = finalResolution
                f.timecode = timecode
                try f.update(db)
            }
        } catch {
            await markFailed(fileId: fileId, dbPool: dbPool)
        }
    }

    /// Best-effort start timecode from the asset's timecode track (if it has
    /// one), decoded from the first sample's raw frame count via
    /// `AVAssetReader` — `nil` on any failure or absence, per the milestone's
    /// "best effort, NULL if unavailable; keep it simple" instruction. Does not
    /// distinguish drop-frame from non-drop-frame timecode; `frameQuanta` is
    /// treated as a plain frames-per-second divisor, which is the simplest
    /// reading that's still correct for the common non-drop-frame case.
    private static func extractTimecode(asset: AVURLAsset) async -> String? {
        guard let track = try? await asset.loadTracks(withMediaType: .timecode).first else { return nil }
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        guard let sampleBuffer = output.copyNextSampleBuffer(),
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLength, dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer, totalLength >= 4 else { return nil }

        let frameNumber: UInt32 = dataPointer.withMemoryRebound(to: UInt8.self, capacity: 4) { bytes in
            (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        }

        let frameQuanta = CMTimeCodeFormatDescriptionGetFrameQuanta(formatDescription)
        guard frameQuanta > 0 else { return nil }

        let fps = Int(frameQuanta)
        let totalFrames = Int(frameNumber)
        let ff = totalFrames % fps
        let totalSeconds = totalFrames / fps
        let ss = totalSeconds % 60
        let mm = (totalSeconds / 60) % 60
        let hh = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF),
        ]
        let raw = String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? raw : trimmed
    }

    // MARK: - Image

    private static func processImage(
        fileId: String, sourceURL: URL, thumbnailsURL: URL, dbPool: DatabasePool
    ) async {
        guard FileManager.default.isReadableFile(atPath: sourceURL.path),
              let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            await markFailed(fileId: fileId, dbPool: dbPool)
            return
        }

        var resolutionValue: String?
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int {
            resolutionValue = "\(width)x\(height)"
        }
        let resolution = resolutionValue

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            await markFailed(fileId: fileId, dbPool: dbPool)
            return
        }

        guard writeHEIC(thumbnail, fileId: fileId, thumbnailsURL: thumbnailsURL) else {
            await markFailed(fileId: fileId, dbPool: dbPool)
            return
        }

        try? await dbPool.write { db in
            guard var f = try FileRecord.fetchOne(db, key: fileId) else { return }
            f.thumbState = .done
            f.resolution = resolution
            try f.update(db)
        }
    }

    // MARK: - Shared

    /// Encodes `cgImage` as HEIC to `thumbnailsURL/<fileId>.heic`. Returns `false`
    /// on any encode failure.
    ///
    /// Simplest-option choice, per the milestone: if HEIC encoding fails, this
    /// does *not* fall back to writing a `.jpg` alongside it. Both
    /// `FileThumbnailGridView` and `FileDetailPane` only ever look up
    /// `<fileId>.heic` (that lookup path was intentionally left unchanged by this
    /// milestone), so a `.jpg` fallback would be silently invisible in the UI
    /// without also changing those views — which this milestone explicitly avoids.
    /// Marking the row `failed` instead is simpler and consistent with what the UI
    /// can actually show; `failed` is retryable (reset to `pending`) if needed.
    private static func writeHEIC(_ cgImage: CGImage, fileId: String, thumbnailsURL: URL) -> Bool {
        let url = thumbnailsURL.appendingPathComponent("\(fileId).heic")
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.heic.identifier as CFString, 1, nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination)
    }

    private static func markFailed(fileId: String, dbPool: DatabasePool) async {
        try? await dbPool.write { db in
            guard var f = try FileRecord.fetchOne(db, key: fileId) else { return }
            f.thumbState = .failed
            try f.update(db)
        }
    }
}
