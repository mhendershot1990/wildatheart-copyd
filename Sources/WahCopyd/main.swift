import CopydCore
import CopyEngineKit
import Foundation

// wah-copyd — headless transfer helper for the Wild at Heart launcher.
//
// Usage: wah-copyd [--home <dir>] [--spool <dir>] [--ffprobe <path>] [--no-volume-watch]
//
// Speaks newline-delimited JSON (`wah-copyd/1`) on stdin/stdout; see
// CopydServer. Diagnostics go to stderr. Exits after pausing running jobs
// when stdin closes (the launcher went away), on SIGTERM/SIGINT, or on the
// `shutdown` command.

setvbuf(stdout, nil, _IOLBF, 0)

func argument(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

if CommandLine.arguments.contains("--version") {
    print("wah-copyd \(CopydVersion.current) (\(CopydVersion.protocolVersion))")
    exit(0)
}

let home = CopydHome(
    root: argument("--home").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? CopydHome.defaultRoot,
    spool: argument("--spool").map { URL(fileURLWithPath: $0, isDirectory: true) }
)
let out = LineWriter.fileHandle(FileHandle.standardOutput)

let server: CopydServer
do {
    server = try CopydServer.open(
        home: home, out: out, ffprobe: FFprobe.locate(explicit: argument("--ffprobe")), onShutdown: { exit(0) }
    )
} catch {
    out.send(["event": "fatal", "message": "cannot open state at \(home.root.path): \(error)"])
    exit(1)
}

Task {
    do {
        try await server.startup(watchVolumes: !CommandLine.arguments.contains("--no-volume-watch"))
    } catch {
        out.send(["event": "fatal", "message": "startup failed: \(error)"])
        exit(1)
    }

    // Read requests on a dedicated thread (readLine blocks). Each request is
    // handled on its own task, so a slow command (a big scan) never blocks
    // pause/cancel; clients correlate responses by `id`.
    Thread {
        while let line = readLine(strippingNewline: true) {
            Task { await server.handle(line: line) }
        }
        Task { await server.shutdown(reason: "stdin closed") }
    }.start()
}

// Top-level globals initialize in order, so declare before first use.
nonisolated(unsafe) var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { Task { await server.shutdown(reason: "signal \(sig)") } }
    source.resume()
    signalSources.append(source)
}

RunLoop.main.run()
