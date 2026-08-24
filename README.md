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

## v2 features

Everything below was added after v1, across milestones V2-M1 through V2-M7 (the
final milestone):

- **Multi-hash + verify modes**: beyond the always-on xxh64, a job can also
  compute xxh3, MD5, SHA-1, SHA-256, and/or C4 per file; `.standard` verify
  checks every destination against the in-memory source hash, `.paranoid` also
  re-reads the source from disk afterward to catch it having changed mid-copy.
- **ASC-MHL v2 manifests** at every completed destination, plus a legacy MHL v1
  export, plus **"Verify MHL…"** — checking files on disk against an external
  ASC-MHL folder or `.mhl` file, with no dependency on this library's own
  records.
- **Pro-format clips**: ARRIRAW/DNG/EXR image sequences and RED `.RDC` clips are
  detected and grouped as a single `clip` row, with a "middle frame" thumbnail
  and frame-count/range metadata, rather than being registered as thousands of
  loose files.
- **Camera-card intelligence**: `CardDetector` recognizes RED, ARRI, Sony,
  Blackmagic, and DJI card layouts from a shallow scan and derives a best-effort
  reel/roll name, used for the new-offload sheet's default label and (V2-M7) the
  card-insert offer below.
- **Per-destination independence, retries, and filters**: one destination
  failing never drags a sibling destination down (it still gets verified,
  its own `fileInstance` rows, and its own MHL manifest); a job can configure
  how many total attempts a failed file gets; include/exclude glob filters and
  a hidden-file skip narrow what a source scan registers at all.
- **Parallel jobs**: up to `maxConcurrentJobs` jobs run at once, provided their
  source/destination volume sets are pairwise disjoint — never two jobs
  fighting over the same physical disk.
- **Settings**: an app-wide `Settings` scene (Cmd-,) for the operator name (MHL
  creator info), every new-offload default, copy-engine performance tunables,
  and the notification toggles below.
- **Reports**: a PDF report (optionally with a contact-sheet of thumbnails),
  CSV, and Avid-style ALE export, for either a whole asset/folder selection or
  a single job.
- **Offload presets**: a named, reusable bundle of destinations, an optional
  `{date}`/`{label}`/`{reel}`/`{volume}` label/subfolder template
  (`TemplateRenderer`), hash algorithms, and verify mode — applied from a
  picker at the top of the new-offload sheet, or saved fresh via
  "Save as Preset…".
- **Eject when done**: an offload job whose source is a mounted volume's own
  root can be flagged to eject that volume automatically once the job
  completes.
- **Camera-card-insert offer**: mounting a recognized, not-yet-registered
  camera card while a library is open offers to open the new-offload sheet
  pre-filled with it (ignorable per card, per session).
- **Notifications**: job completed/failed/suspended (volume loss) each post a
  system notification, honoring their own `Settings` toggle — see the bundle
  caveat below.
- **Inline playback**: selecting a single video file attempts to play it
  in-pane (`AVPlayer`/`VideoPlayer`) from whichever verified copy — or, failing
  that, the original source — actually exists on disk right now; anything
  `AVFoundation` can't play (most RAW/proprietary codecs) falls back to the
  thumbnail with a "Preview not supported" caption, unchanged from before.

## v1 limitations (still apply)

- No vendor RAW *decoders* — inline playback and thumbnailing both still only
  handle what `AVFoundation`/`ImageIO` can already read; an R3D/BRAW/ARX file
  (or most MXF) shows its thumbnail (if any) with a "not supported" caption
  rather than playing, and a thumbnail attempt on one that fails ends up
  `failed` (retryable, but not auto-retried) or `unsupported`.
- No sandboxing and no `.app` bundle/code signing — this runs as a bare `swift
  run`/`.build/debug` executable, full-disk-access permissions permitting.
  **Notifications specifically require a real app bundle**: `UNUserNotificationCenter`
  needs `Bundle.main.bundleIdentifier` to be non-nil, which a bare executable
  never has — this build instead logs notifications to stderr
  (`LoggingJobNotifier`) rather than attempting (and likely crashing on) the
  real API. Everything else in this README's v2 feature list works exactly the
  same either way.
- A simplified ASC-MHL chain file, not the real tool's `c4`-hashed
  `ascmhldirectory` chaining (see the ASC-MHL note above).
- An offload preset's `name` is enforced unique at the schema level; saving a
  second preset under an already-used name is a plain error, not a
  save-over-the-existing-one.
