import Foundation

/// Technical metadata for one media file — the fields the wildatheart server
/// stores on `clips` (codec, size, fps, timecode, duration, audio).
public struct ProbeFields: Equatable, Sendable {
    public var container: String?
    public var codec: String?
    public var codecTag: String?
    public var profile: String?
    public var pixelFormat: String?
    public var width: Int?
    public var height: Int?
    /// Rational, e.g. `24000/1001`.
    public var fps: String?
    public var durationSeconds: Double?
    public var durationFrames: Int?
    /// `HH:MM:SS:FF` (or `;` for drop-frame), from the video stream, a
    /// timecode track or the container — first one found.
    public var startTimecode: String?
    public var audioCodec: String?
    public var audioChannels: Int?
    public var audioSampleRate: Int?
    public var cameraModel: String?
    public var cameraSerial: String?
    public var reelName: String?

    public init() {}

    public var json: JSONObject {
        var object: JSONObject = [:]
        func put(_ key: String, _ value: Any?) { if let value { object[key] = value } }
        put("container", container); put("codec", codec); put("codecTag", codecTag); put("profile", profile)
        put("pixelFormat", pixelFormat); put("width", width); put("height", height); put("fps", fps)
        put("durationSeconds", durationSeconds); put("durationFrames", durationFrames)
        put("startTimecode", startTimecode); put("audioCodec", audioCodec); put("audioChannels", audioChannels)
        put("audioSampleRate", audioSampleRate); put("cameraModel", cameraModel)
        put("cameraSerial", cameraSerial); put("reelName", reelName)
        return object
    }

    /// Fills fields that are still empty from `other` (header data never
    /// overrides what ffprobe measured).
    public mutating func fillGaps(from other: ProbeFields) {
        container = container ?? other.container; codec = codec ?? other.codec
        codecTag = codecTag ?? other.codecTag; width = width ?? other.width; height = height ?? other.height
        fps = fps ?? other.fps; durationSeconds = durationSeconds ?? other.durationSeconds
        durationFrames = durationFrames ?? other.durationFrames; startTimecode = startTimecode ?? other.startTimecode
        audioChannels = audioChannels ?? other.audioChannels; cameraModel = cameraModel ?? other.cameraModel
        cameraSerial = cameraSerial ?? other.cameraSerial; reelName = reelName ?? other.reelName
    }

    public var isEmpty: Bool { self == ProbeFields() }
}

/// Runs the bundled LGPL `ffprobe` (see scripts/ffprobe) and parses its JSON.
public struct FFprobe: Sendable {
    public let executable: URL
    public var timeout: TimeInterval = 30

    public init(executable: URL, timeout: TimeInterval = 30) {
        self.executable = executable
        self.timeout = timeout
    }

    /// Explicit path → `ffprobe` next to this executable (how the launcher
    /// bundles it) → the repo's `.build/ffprobe/ffprobe` (development) → PATH.
    public static func locate(explicit: String? = nil) -> FFprobe? {
        var candidates: [URL] = []
        if let explicit { candidates.append(URL(fileURLWithPath: explicit)) }
        // Both the path as launched and with symlinks resolved: `.build/release`
        // is itself a symlink to `.build/<triple>/release`.
        let executables = [Bundle.main.executableURL, Bundle.main.executableURL?.resolvingSymlinksInPath()].compactMap { $0 }
        for exe in executables {
            let dir = exe.deletingLastPathComponent()
            candidates.append(dir.appendingPathComponent("ffprobe"))  // bundled next to wah-copyd
            // Development: walk up to the `.build` folder → .build/ffprobe/ffprobe
            var parent = dir
            for _ in 0..<3 {
                if parent.lastPathComponent == ".build" {
                    candidates.append(parent.appendingPathComponent("ffprobe/ffprobe"))
                    break
                }
                parent = parent.deletingLastPathComponent()
            }
        }
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("ffprobe"))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }.map { FFprobe(executable: $0) }
    }

    public enum Failure: Error, Equatable {
        case timedOut
        case failed(String)
    }

    /// `ffprobe -version`'s first line, e.g. `ffprobe version 9.0.3 …`.
    public func version() -> String? {
        guard case let .success(data) = run(["-hide_banner", "-version"]) else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init)
    }

    public func probe(_ url: URL) -> Result<ProbeFields, Failure> {
        switch run(["-v", "error", "-print_format", "json", "-show_format", "-show_streams", url.path]) {
        case let .success(data):
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else {
                return .failure(.failed("ffprobe returned no JSON"))
            }
            return .success(Self.parse(object))
        case let .failure(failure):
            return .failure(failure)
        }
    }

    /// Runs ffprobe, killing it after `timeout`. Stdout is drained on a
    /// background thread so a large output can't deadlock on a full pipe.
    private func run(_ arguments: [String]) -> Result<Data, Failure> {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return .failure(.failed("cannot run ffprobe: \(error)")) }

        var output = Data()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            output = stdout.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }
        let timedOut = drained.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            drained.wait()
        }
        process.waitUntilExit()
        if timedOut { return .failure(.timedOut) }
        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderr.fileHandleForReading.availableData, as: UTF8.self)
            return .failure(.failed(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300).description))
        }
        return .success(output)
    }

    // MARK: - JSON → fields

    public static func parse(_ object: JSONObject) -> ProbeFields {
        var fields = ProbeFields()
        let format = object["format"] as? JSONObject ?? [:]
        let streams = object["streams"] as? [JSONObject] ?? []
        let formatTags = format["tags"] as? [String: Any] ?? [:]
        fields.container = (format["format_name"] as? String)?.split(separator: ",").first.map(String.init)
        fields.durationSeconds = double(format["duration"])

        let video = streams.first { $0["codec_type"] as? String == "video" && !isAttachedPicture($0) }
        if let video {
            fields.codec = video["codec_name"] as? String
            fields.codecTag = (video["codec_tag_string"] as? String).flatMap { $0.hasPrefix("[") ? nil : $0 }
            fields.profile = video["profile"] as? String
            fields.pixelFormat = video["pix_fmt"] as? String
            fields.width = video["width"] as? Int
            fields.height = video["height"] as? Int
            fields.fps = rational(video["r_frame_rate"]) ?? rational(video["avg_frame_rate"])
            fields.durationSeconds = double(video["duration"]) ?? fields.durationSeconds
            fields.durationFrames = int(video["nb_frames"])
        }
        if fields.durationFrames == nil, let seconds = fields.durationSeconds, let fps = fields.fps,
           let rate = fpsValue(fps), rate > 0 {
            fields.durationFrames = Int((seconds * rate).rounded())
        }

        let audio = streams.filter { $0["codec_type"] as? String == "audio" }
        if !audio.isEmpty {
            fields.audioCodec = audio[0]["codec_name"] as? String
            fields.audioChannels = audio.compactMap { $0["channels"] as? Int }.reduce(0, +)
            fields.audioSampleRate = int(audio[0]["sample_rate"])
        }

        let tagSets = streams.compactMap { $0["tags"] as? [String: Any] } + [formatTags]
        fields.startTimecode = (video?["tags"] as? [String: Any])?["timecode"] as? String
            ?? tagSets.lazy.compactMap { $0["timecode"] as? String }.first
        fields.cameraModel = firstTag(tagSets, matching: ["com.apple.quicktime.model", "model", "camera_model"])
        fields.cameraSerial = firstTag(tagSets, matching: ["com.apple.quicktime.camera.identifier", "serial", "camera_serial"])
        fields.reelName = firstTag(tagSets, matching: ["reel_name", "reel", "com.apple.proapps.reel"])
        return fields
    }

    private static func isAttachedPicture(_ stream: JSONObject) -> Bool {
        ((stream["disposition"] as? JSONObject)?["attached_pic"] as? Int) == 1
    }

    private static func firstTag(_ tagSets: [[String: Any]], matching keys: [String]) -> String? {
        for tags in tagSets {
            for (key, value) in tags where keys.contains(key.lowercased()) {
                if let string = value as? String, !string.isEmpty { return string }
            }
        }
        return nil
    }

    private static func rational(_ value: Any?) -> String? {
        guard let string = value as? String, string != "0/0", fpsValue(string).map({ $0 > 0 }) == true else { return nil }
        return string
    }

    static func fpsValue(_ rational: String) -> Double? {
        let parts = rational.split(separator: "/").compactMap { Double($0) }
        guard parts.count == 2, parts[1] != 0 else { return parts.count == 1 ? parts[0] : nil }
        return parts[0] / parts[1]
    }

    private static func double(_ value: Any?) -> Double? {
        (value as? String).flatMap(Double.init) ?? (value as? NSNumber)?.doubleValue
    }

    private static func int(_ value: Any?) -> Int? {
        (value as? String).flatMap { Int($0) } ?? (value as? NSNumber)?.intValue
    }
}
