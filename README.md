# Offload

Offload is a macOS media offload tool: register camera cards or arbitrary folders
into a library, copy their contents to one or more destinations with byte-for-byte
verification (xxh64), or just index a source in place without copying. Every
offload/index job is resumable — pause, cancel, and crash recovery are all
first-class — and every file gets a background-generated thumbnail plus a handful
of cheap metadata fields (duration, codec, resolution, timecode) once a video or
image copy/index finishes.

## Requirements

- macOS 14 (Sonoma) or later
- Swift 6.0.3 toolchain (Xcode 16+, or a standalone `swift` toolchain of that
  version)
- No other runtime dependencies — pure SPM, one external package (GRDB.swift)

## Building, testing, running

This is a plain Swift Package Manager project — no Xcode project file, no app
bundle.

```sh
swift build            # build all targets
swift test             # run the full test suite (LibraryKitTests, CopyEngineKitTests, ThumbnailKitTests)
swift run Offload      # launch the app
```

`swift run` launches a bare, unsandboxed executable (there's no `.app` bundle or
code signing in v1 — see Limitations below), so the very first thing the app does
on launch is force itself into the foreground (`NSApplication.setActivationPolicy`
+ `activate`) since a bare executable otherwise never gets a key window.

## Library bundle format

A library is a `Name.offloadlib/` directory (not a real macOS bundle — just a
plain folder Offload manages) containing:

- `library.sqlite` — a GRDB (SQLite, WAL-mode) database holding the folder tree,
  registered assets, files, copy jobs/tasks, and their outcomes. This is the
  single source of truth for everything the app shows.
- `thumbnails/` — one `<fileId>.heic` per file that has a generated thumbnail.
  Nothing else references files by path inside this folder; it's purely a cache
  keyed by file id and can be safely deleted (thumbnails will regenerate — well,
  once a "reset failed to pending" retry path exists; for now, deleting it just
  means those files show their media-kind icon again instead of a thumbnail).

Everything else (job state, hashes, verified-copy records, per-file metadata) lives
in `library.sqlite`; nothing about a job's progress or a file's verification status
is ever stored anywhere else.

## ASC-MHL note

Every completed offload job writes an [ASC-MHL](https://github.com/ascmitc/mhl)
generation manifest (`ascmhl/NNNN_<dest>_<timestamp>.mhl`) to each destination
root, listing every copied file's relative path, size, xxh64 hash, and hash date —
the generation-file structure (element names, attributes, filename convention) was
checked against a real example from the ascmhl project and matches. The
**chain file** that links generations together (`ascmhl/ascmhl_chain.xml`) is a
deliberate simplification: the real ascmhl tool chains generations via a
`c4`-hashed `ascmhldirectory` document; this project instead writes a simpler
`hashchain`/`xxh64` chain keyed on its own xxh64 hasher. A completed job's MHL
write is best-effort — if it fails, the copy itself (already verified) is
unaffected; the failure is appended to the job's `errorSummary` instead of
reverting the job away from `.completed`.

## v1 limitations

Deliberately out of scope for this version:

- No vendor RAW decoders (e.g. camera-proprietary raw video/image formats) — only
  what `AVFoundation`/`ImageIO` can already read is thumbnailed; anything else
  ends up `failed` (retryable, but not auto-retried) or `unsupported`.
- No in-app media playback — thumbnails only, no scrubbing/preview player.
- No reports (CSV/PDF export of a job or library) — the UI is the only place
  results are visible.
- No sandboxing and no `.app` bundle/code signing — this runs as a bare `swift
  run`/`.build/debug` executable, full-disk-access permissions permitting.
- A simplified ASC-MHL chain file, not the real tool's `c4`-hashed
  `ascmhldirectory` chaining (see above).
- Volume-loss detection is path-based (`hasPrefix` on a standardized path), not
  volume-UUID-based — it can't tell a truly-vanished volume apart from one
  that's been remounted at a different path. The schema has room for the more
  robust version (`CopyDestinationRecord.volumeUUID`,
  `CopyJobRecord.sourceVolumeUUID`) but nothing populates those columns yet.
