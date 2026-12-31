# wah-copy (`wah-copyd`)

The copy engine behind Wild at Heart offloads. It replaces Hedge OffShoot. It is a
headless macOS helper, `wah-copyd`, that the wildatheart Electron launcher starts
and drives over newline-delimited JSON on stdin/stdout.

What it does:

- Copies a card or folder to one or more destinations from a single read of the
  source, then verifies every destination byte-for-byte (unless the job asks
  for `none`, see "Verify modes").
- Hashes with xxh64 always, plus optional xxh3, MD5, SHA-1, SHA-256 and C4.
  Verify mode `none`, `standard` or `paranoid`.
- Writes ASC-MHL v2 manifests and keeps a durable job queue that runs one
  job at a time.
- Supports pause, resume, cancel and retry, and recovers after a crash.
- **Resumes interrupted files from where they stopped** rather than from
  byte 0. Every 256 MiB it flushes the partial files and records a
  checkpoint. On resume it re-reads the source up to that point to rebuild
  the hashes, and only continues if every destination's partial still
  matches; otherwise it starts the file over.
- **Verifies the source as well as the copies:**
  - Before copying, the source must still have the size and modification
    time the scan recorded.
  - It must not change while it's being read.
  - It must match the card's own ASC-MHL / MHL checksums, if the card has
    them. Any algorithm the card's manifest uses is computed too.
  - Unreadable sectors are retried with smaller reads, and if they still
    fail the error is reported with its byte offset.
- Keeps memory use bounded on very large jobs: on a 250k-file / 7 GB card,
  peak memory is about 250 MB (see `scripts/stress`).
- **Reads clip metadata** after each offload or index job (see "Clip
  metadata" below):
  - identifies each file's format from its first bytes rather than its
    extension
  - uses the bundled LGPL ffprobe for codec, resolution, frame rate,
    duration, timecode and audio
  - for RED and BRAW, reads basic metadata from the files the camera writes
    alongside the clip (`.RMD`, `.sidecar`) and from RED's clip-naming
    convention
- Suspends a job when one of its volumes is removed, and resumes it automatically
  when the volume comes back.
- Writes a per-job transfer log (`wah-transfer-log/1`) that the wildatheart
  server reconciles against the card manifest.

The SwiftUI "Offload" app that used to live here has been retired. Its last
version is tagged `v2-gui-final`, and its sources are kept, unbuilt, under
`Archive/OffloadGUI/`.

## Requirements

- macOS 14 (Sonoma) or later
- Swift 6.0.3 toolchain
- One external package (GRDB.swift)

## Building, testing, running

```sh
swift build --product wah-copyd     # .build/debug/wah-copyd
swift test                          # all suites, including CopydCoreTests
swift build -c release --product wah-copyd   # what the launcher bundles
```

```
wah-copyd [--home <dir>] [--spool <dir>] [--ffprobe <path>] [--no-volume-watch] [--version]
```

| Path | Default |
|---|---|
| `--home` | `~/Library/Application Support/WildAtHeart/copyd` |
| `--spool` | `<home>/../transfer-spool` |

The home folder holds:

- `copyd.offloadlib/`: the SQLite library (queue, tasks, hashes, job refs)
- `transfer-logs/<jobId>.ndjson`
- `manifests/<scanId>.ndjson`
- `metadata/<jobId>.ndjson`
- `reports/<jobId>/` (PDF, CSV, ALE)

The helper exits on the `shutdown` command, when stdin closes (the launcher went
away) or on SIGTERM/SIGINT. Before exiting it pauses every running or queued job
so it can be resumed later.

### Trying it from the terminal (`scripts/try/try-offload.py`)

A stdlib-only Python driver for the release build (test tool T1 in
wildatheart `dev-docs/12-local-test-plan.md`, Phase 2). Each command starts
the helper with a persistent `--home` (default `$TMPDIR/wah-try/home`, or
`WAH_TRY_HOME`), prints live progress and a summary, and shuts it down.

```sh
T=scripts/try/try-offload.py
python3 $T scan /Volumes/A001
python3 $T offload /Volumes/A001 --dest /tmp/a/A001 --dest /tmp/b/A001 --hash md5 --reports pdf,csv,ale
python3 $T offload /Volumes/A001 --dest … --kill-after-bytes 1G    # crash mid-copy, then:
python3 $T resume                                                   # resumes mid-file
python3 $T offload /tmp/card --dest … --modify-source CLIP/x.mov    # source-changed test
python3 $T offload /Volumes/A001 --dest /tmp/a/A001 --overwrite     # replace files already there
python3 $T verify <jobId>          # re-hash a job's copies;  verify <dest folder> checks its ascmhl/
python3 $T report <jobId> --pdf --csv --ale [--next-to-mhl]
python3 $T plan /Volumes/A001 -o plan.ndjson --skip '*.jpg' --route '*.wav=01_ORIGINALS/AUDIO' \
        --default-folder 01_ORIGINALS/VIDEO --dest … && python3 $T offload /Volumes/A001 --dest … --plan plan.ndjson
python3 $T jobs | status | job <id> | retry <id> | cancel <id> | probe <id>
```

Ctrl-C (or `kill`) pauses the job cleanly; `resume` continues it. `--raw FILE`
keeps every protocol line; the helper's stderr goes to `<home>/../wah-copyd.stderr.log`.

## Releasing

A release is a universal (arm64 + x86_64) `wah-copyd` plus the bundled LGPL
ffprobe (`scripts/ffprobe`), packaged for the launcher:

| Asset | Contents |
|---|---|
| `wah-copyd-<version>.zip` | `bin/wah-copyd`, `bin/ffprobe`, `licenses/` (LGPL text, FFmpeg notice, source offer, `build-ffprobe.sh`, GRDB and xxHash licences), `release.json` |
| `wah-copyd-<version>.zip.sha256` | `<hex>  <name>` |
| `release.json` | `{"min_server_api": "1.0", "version", "protocol": "wah-copyd/1", "ffmpeg", "commit", "signed"}` |
| `ffmpeg-<x.y.z>.tar.xz` | the unmodified FFmpeg source ffprobe was built from (LGPL 2.1 §6) |

This is the shape `wah-server software sync` reads (one `.zip`, its
`.zip.sha256`, optional `release.json`).

**Build locally** (bash 3.2 is fine; output in `.build/dist/`):

```sh
scripts/release/build-release.sh 0.2.0          # or no argument on a v* tag
CODESIGN_IDENTITY="Developer ID Application: …" scripts/release/build-release.sh 0.2.0
```

The version must equal `CopydVersion.current` (what `wah-copyd --version`
reports); the script fails otherwise. ffprobe is reused from `.build/ffprobe`
when it was built for the pinned FFmpeg version, otherwise
`scripts/ffprobe/build-ffprobe.sh` runs (a few minutes). Without
`CODESIGN_IDENTITY` the binaries are unsigned, with a warning. With it they
are signed with the hardened runtime, and the zip is notarized when
`APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD` and `APPLE_TEAM_ID` are set too.

**Cut a release** (maintainer only; Claude does this only when asked):

1. In a PR, bump `CopydVersion.current` in `Sources/CopydCore/EventSpool.swift`. Merge it.
2. Tag the merge commit on the default branch and push the tag:
   `git tag -a v0.2.0 -m "wah-copyd 0.2.0" && git push origin v0.2.0`.
3. `.github/workflows/release.yml` checks the tag is on the default branch,
   runs the tests, builds with the script (signing and notarizing only if
   the secrets below exist) and creates a **draft** GitHub Release with the
   four assets.
4. Check the draft, then publish it. Drafts are invisible to the launcher
   build and to `software sync`.

Repository secrets (all optional; same names as the launcher):
`MAC_CERT_P12_BASE64` + `MAC_CERT_PASSWORD` (Developer ID Application
certificate, base64 `.p12`) for signing, and `APPLE_ID`,
`APPLE_APP_SPECIFIC_PASSWORD`, `APPLE_TEAM_ID` for notarization.

CI (`.github/workflows/ci.yml`) runs `swift build` and `swift test` on every
PR and on pushes to the default branch.

## Protocol (`wah-copyd/1`)

One JSON object per line, in both directions.

```jsonc
// request
{"id": 7, "cmd": "startJob", "params": {...}}
// response (exactly one per request, same id)
{"id": 7, "ok": true, "result": {...}}
{"id": 7, "ok": false, "error": {"code": "bad_request|unknown_command|not_found|invalid_state|failed", "message": "..."}}
// event (unsolicited, no id)
{"event": "progress", "jobId": "...", "bytesDone": 123, "filesDone": 4, "externalRef": "..."}
```

Requests are handled concurrently, so match responses to requests by `id`.

### Commands

| cmd | params | result |
|---|---|---|
| `hello` | none | protocol, version, home, spool, pid, supported hash algorithms, `reportFormats` |
| `status` | none | queue order, active jobs, number of spool files waiting |
| `scan` | `source`, `filter?`, `frameExtensions?` (see "Frame sequences") | summary: `fileCount`, `totalBytes`, `clipCount`, `vendor`, `reelName`, `isCameraCard`, `kinds`, `manifestPath`. The file list stays in the NDJSON manifest; it never goes over the pipe. |
| `group` | `manifestPath` (from `scan`) | `{clipsPath, formats, groupCount}`: the files sorted into clips with their sidecars (see "Clips") |
| `startJob` | `source`, `destinations[]`, `label`, `mode?` (`offload`, `index`), `planPath?` (see "Copy plans"), `hashAlgos?`, `verifyMode?` (`none`, `standard`, `paranoid`; default `standard`; see "Verify modes"), `maxRetries?` (default 2), `preserveAttributes?` (`none`, `datesPerms`, `full`), `filter?` (`include[]`, `exclude[]`, `skipHidden`), `ejectSourceWhenDone?`, `overwrite?` (default false; see "Existing target files"), `frameExtensions?` (see "Frame sequences"), `externalRef?`, `metadata?`, `reports?` (`["pdf", "csv", "ale"]`, default none; see "Reports"), `start?` (default true) | job detail, including destination ids |
| `pause`, `resume`, `cancel` | `jobId` | job detail |
| `retry` | `jobId` (a paused, suspended or failed job) | job detail. Only failed and unfinished files run again. |
| `rerun` | `jobId`, `label?`, `externalRef?`, `reports?`, `overwrite?` (default: the original's), `start?` | new job with the original job's settings, including its plan targets, `frameExtensions` and `reports`. Into the same destinations the original's copies are already there, so without `overwrite` every file is refused (`target_exists`). |
| `verify` | `jobId` | new job that re-hashes every copy the earlier job made and compares it with the source hashes. A copy made with `none` that matches counts as verified in the library from then on; the earlier job's transfer log doesn't change. |
| `mhlVerify` | `manifestPath`, `label?` | new job that checks a folder against its ASC-MHL history or an MHL v1 file |
| `moveJob` | `jobId`, `direction` (`up`, `down`) | queue order (see "Queue") |
| `jobs` | `limit?` | recent jobs |
| `job` | `jobId` | job detail |
| `transferLog` | `jobId` | rewrites the transfer log and returns `transferLogPath` |
| `probe` | `jobId` | re-probes a finished job's media and returns `metadataPath` plus counts by status |
| `report` | `jobId`, `formats?` (default all: `pdf`, `csv`, `ale`), `outputDir?` (default `<home>/reports/<jobId>`), `targetBase?` (one target folder only), `nextToMHL?` (default false) | renders reports for a finished job: `{jobId, reports: [...], metadataRecords}` (same shape as `reportsReady`). `invalid_state` while the job is running or queued. |
| `shutdown` | none | pauses jobs, then exits |

`scan` and `startJob` fail (code `failed`) if any folder in the source can't be
read; the message names the folder. macOS's own locked system folders are skipped.

`externalRef` is the client's id for the job (for wildatheart, the server's
offload uuid). `metadata` is any JSON object. Both are echoed on every event for
that job.

### Events

| event | when |
|---|---|
| `ready` | startup finished. Lists `recoveredJobIds` (found mid-run, left paused) and `requeuedJobIds` (were queued, queued again). |
| `jobAccepted` | a job was created |
| `jobState` | a job's state changed (`scheduled`, `running`, `paused`, `suspended`, `cancelled`, `completed`, `failed`). `completed` is sent only after MHL manifests are on disk. |
| `progress` | at most 4 per second per job, plus one per finished file |
| `fileFinished` | a file finished a copy and verify attempt. Includes source hashes and each destination's result: `{"id", "rootPath", "verified", "error"?}`. With verify mode `none`, a good copy has `verified: false` and no `error`. On failure it includes `failureKind`: `source_changed`, `source_read_error`, `source_manifest_mismatch`, `source_open_error`, `destination`, `paranoid_mismatch` or `target_exists` (every failed destination already had a file at the target path; see "Existing target files"). `resumedFromOffset` is set if the file continued from a checkpoint, and `notes` explains a rejected checkpoint. |
| `jobCompleted` | a completed or failed job's transfer log is written (`transferLogPath`) |
| `metadataReady` | clip metadata for a finished offload/index job is written (`metadataPath`, `counts`) |
| `reportsReady` | reports were written, by the `report` command (`trigger: "command"`) or automatically after `metadataReady` for a job started with `reports` (`trigger: "jobCompleted"`). Lists every file written; see "Reports". Not spooled. |
| `memoryPressure` | the buffer budget shrank or recovered (`level`: `normal`, `warning`, `critical`) |
| `volumeRemoved` | a running job's volume unmounted; the job is suspended |
| `autoResumed` | a suspended job's volumes are all back; the job is queued again |
| `shutdown`, `fatal`, `internalError` | lifecycle and diagnostics |

`fatal` means the helper can't start; it exits 1 right after. Its `code` is
`store_newer_than_helper` (a newer helper migrated the store with a breaking
change; the line also has `storeMinReaderLevel`, `helperReaderLevel`,
`helperVersion`, `setBy` and `unknownMigrations`, and the store is left
untouched; see "Schema compatibility"), `state_unavailable` (the state
directory or store can't be opened) or `startup_failed`.

### Queue

Jobs of every kind run one at a time, in queue order. A new, resumed, retried or
auto-resumed job goes to the end of the queue; `moveJob` moves a waiting job. A
job that is paused, suspended (drive unplugged), failed or cancelled lets the
next one start.

### Verify modes

| `verifyMode` | After writing each copy | Copy's state |
|---|---|---|
| `none` | compares its file size only; the copy is not read back | `written` |
| `standard` | reads it back and compares checksums | `verified` |
| `paranoid` | the same, then reads the source again too | `verified` |

A copy that doesn't match is removed and fails with `failureKind`
`destination`, in every mode. The source is hashed while it is copied in every mode.

**A copy made with `none` is never reported as verified.** Its job still ends
`completed`, but the job writes no ASC-MHL, and reports say "Copied, not verified".

### Clips

`group` sorts a scan's files into clips. It knows RED, Sony XAVC, Sony X-OCN,
Canon, BRAW and ARRIRAW cards, image sequences, and single video, audio and still
files. One source can mix them. The rules are in `CameraRules.swift`; a new camera
is a new rule there. The result is an NDJSON file next to the manifest (`wah-clips/1`):

1. `{"schema", "formats"}`
2. one line per clip: `{"name", "rule", "files": [{"path", "size", "role"}]}`. `rule` is
   the camera format, `sequence`, `generic`, `package` (a Mac package, e.g. a Final Cut
   library) or `file` (anything that isn't a clip). `role` is `essence`, `audio`, `still`,
   `sidecar` or `other`. Names are unique.
3. `{"cardFiles", "clutter"}`: the card's own index files and thumbnails, and
   Finder or Windows leftovers. Every scanned file is in exactly one place.

The frame list below doesn't affect it. The clip hint in the manifest is older and
only knows RED and image sequences.

### Frame sequences

Only files whose extension is on the frame list form image sequences
(`plate.0001.exr` … → one clip); for anything else a trailing number is a
clip or photo counter. The list is the server's editable `frame` file-type
list (`GET /api/v1/file-types`), which the launcher passes as
`frameExtensions` on `scan` and `startJob` so wah-copyd groups exactly like
the server. Entries are lowercased and a leading dot is dropped; `[]` means
no sequences. Without the param the built-in default is used (`exr dpx cin
ari arx dng tif tiff png tga`, the server's seeded list). `startJob` stores
the list with the job (job detail echoes it, `null` = default) and `rerun`
reuses it; `retry` and `resume` keep the clips grouped at creation.

### Existing target files

A file already at a destination's target path is **never replaced unless the
job was started with `overwrite: true`** (job detail echoes `overwrite`).

- **Default (refuse):** that destination fails for that file with
  `target exists: <path>` (or `target exists and is a directory: <path>`) and
  the existing file is not touched. It is checked before anything is written,
  and again atomically when the copy is renamed into place (`RENAME_EXCL`), so
  a file that appears mid-copy is refused too. The task's `failureKind` is
  `target_exists` when that is the only kind of destination failure. Other
  files keep copying; the job ends `failed`.
- **`overwrite: true` (safe replace):** at rename time the existing file is
  renamed aside to `.<name>.wah-replaced-<tag>` in the same folder (`<tag>`:
  first 8 characters of the task id), the new copy takes its name and is
  verified. Only once it verifies is the backup deleted (with verify mode
  `none`: once its size matches). On a verify failure,
  paranoid source mismatch, pause/cancel during verify, or any other failure,
  the backup is renamed back over the new copy. Directories are never replaced.
- **Pause during verify (large files):** the new copy goes back to
  `<name>.copying` with a full-length checkpoint and the original back to its
  name. Between runs a destination therefore only ever holds the original plus
  our partial, never a backup; `resume` re-verifies the partial and replaces
  the original again (the option is stored with the job).
- **Crash mid-replace:** a backup can be left behind. Startup recovery puts
  back every backup belonging to an unfinished task of the job, and each
  task's next attempt restores its own backup before it starts.
- **Retries** may replace a copy the same task already finished at that path
  in an earlier attempt of the same job, without `overwrite`. A copy that
  fails verification is removed rather than left at the final name.

### Server spool

The helper writes events that the wildatheart server must receive to the spool
folder itself, as `<epoch-ms>-<spool_id>.json`, so they survive a launcher crash:

- `job.accepted`
- `job.state`
- `job.completed` (with `transferLogPath`)
- `file.failed`
- `volume.removed`
- `metadata.ready` (with `metadataPath`)

The launcher's spool sender POSTs them to `/hooks/transfer/events` in order and
deletes each file after a 2xx response.

### Transfer log (`wah-transfer-log/1`)

NDJSON:

1. A header: job, source, hash algorithms, verify mode, destinations, `externalRef`.
2. One line per file:
   `{"path", "size", "state", "attempt", "source": {algo: hash}, "destinations": {destId: {"state", "target", "xxh64"}}, "error"?, "failureKind"?}`
   A destination's `state` is `pending`, `written` (copied with verify mode
   `none`, **not verified**), `verified` or `failed`. `xxh64` is the hash read
   back from that copy, so a `written` one has none. `target` is its path under
   that destination's root. A destination that doesn't get the file isn't listed.
3. A footer: `{"summary": {"files", "done", "failed", "pending", "bytesDone"}}`

It is written from a database cursor, so memory use doesn't depend on how many
files the job has.

### Copy plans

The whole source is always **registered**: every file gets a library row.
A plan then decides what is copied and where. The wildatheart server builds
the plan per clip from its copy rules, and the launcher writes it to an NDJSON
file and passes `planPath` to `startJob`:

```jsonc
{"path": "SOUND/a.WAV", "action": "copy", "targets": {
   "/Volumes/NAS": "Audio/Podcast/D03/SOUND/a.WAV",      // keeps its source folders
   "/Volumes/SHUTTLE": "A001/a.WAV"}}                    // without them
{"path": "DCIM/1.JPG", "action": "skip"}
```

**`action`:**
- `copy`: written to `<destination root>/<target>` at each destination in
  `targets`, all from one read of the source. The keys are the job's
  `destinations`; one that is left out doesn't get the file. A target may drop
  source folders but must keep the file's name. Its target folder is the target
  without the part it shares with the end of `path`.
- `skip`: registered only.
- `in_place`: becomes a hash-only task, but only in an `index` job.

**Other rules:**
- A file missing from the plan is registered only, and is counted as
  `unplannedFiles`.
- Lines without `path` are ignored. A bad action or target (absolute, `..`,
  empty segments, an unknown destination) rejects the whole `startJob`, and so
  do two files with the same target (upper and lower case count as the same).
- The plan is loaded into the database and looked up one folder at a time, so
  plan size doesn't affect memory.

**What changes for a planned job:**
- `startJob` returns
  `plan: {entries, registeredFiles, taskFiles, notCopied, unplannedFiles, …}`.
- A destination root can be a whole share: crash recovery and cancel only look
  in the folders the job was writing to.
- Each target folder gets its own ASC-MHL history (`<targetFolder>/ascmhl`),
  with paths relative to that folder (none with verify mode `none`).

### Reports (PDF, CSV, ALE)

The offload reports of the old GUI, rendered headlessly from the library for
one job:

- **PDF** offload report (US Letter, landscape): summary (job, card, timing
  and throughput, totals, checksums, verify mode, metadata coverage, each
  destination with its verified/not verified/failed counts and ASC-MHL generations), then
  failures (first 200), clips & media (one row per clip or loose video/audio
  file with codec, resolution, fps, duration, start TC, reel and copy status;
  first 2,500), folders (first 1,000) and, **only for jobs of up to 2,000
  files**, every file with its xxh64 and per-destination state. Bigger jobs are
  summarised per clip and per folder; the page says what was left out.
- **CSV**: every file — target path (at its first destination), card path, size, state, failure kind and
  error, clip, probed metadata, one column per hash algorithm, verified copies,
  then `state@<root>` / `path@<root>` / `xxh64@<root>` per destination.
- **ALE** (Avid): one row per clip or loose video/audio file — Name, Tape
  (probed reel, else the card's), Start, End, Duration, Source File (target
  path), Codec, Resolution, Frame Rate, Camera, Files, Copy Status. Durations
  are left blank when the frame rate is unknown.

Clip metadata comes from the job's `wah-metadata/1` file (imported into the
library when a report is made; a clip's record applies to all its files).
Rows are read in pages of 500 (by target folder, then path) or aggregated by
SQLite, so memory doesn't depend on job size.

**Where they go:**
- `report` writes to `outputDir` (default `<home>/reports/<jobId>/`).
- `startJob` with `reports: [...]`: when the job completes or fails (after the
  metadata probe), the job's reports go to `<home>/reports/<jobId>/`, and each
  target folder's report goes **inside the `ascmhl/` folder** of every
  destination that completed with an ASC-MHL history there
  (`<root>[/<targetFolder>]/ascmhl/`). Inside `ascmhl/` they are never picked
  up by a later scan, copy or verify of that folder, and ASC-MHL tools only
  read the `.mhl` and chain files. `report` with `nextToMHL: true` does the
  same.

Files are named `<label>_<first 8 of jobId>_report.{pdf,csv,ale}` and written
to a temp name, then renamed, so a reader never sees half a report. Each entry
in `reports`:

```jsonc
{"format": "pdf", "path": "/…/ascmhl/A001_3f2a9c1d_report.pdf", "sha256": "…", "bytes": 48213,
 "scope": "job|folder", "targetBase"?: "Footage/D03/A/A001", "destinationId"?: "…"}
```

A destination that can't be written is listed in `errors` and doesn't stop
the others.

### Clip metadata (`wah-metadata/1`)

Written to `<home>/metadata/<jobId>.ndjson` after every offload or index
job. The launcher uploads it to the server's
`POST /offloads/{uuid}/clip-metadata`.

**What gets probed** (on the first finished destination, so the card can
already be ejected):
- every video and audio file
- a RED clip once: its first `.R3D` segment, recorded with the segment count
- an image sequence once: its first frame, recorded with the frame range (no frame rate: a single frame has none, and ffprobe would report its 25 fps default)
- standalone stills, but only their image header (no ffprobe run per photo)

At most 2 ffprobe processes run at a time, each with a 30 s timeout.

**File layout:** a header line, one line per record, and a summary line.

```jsonc
{"path": "A001_C002.RDC/A001_C002_001.R3D", "clip": "A001_C002", "format": "r3d",
 "status": "extracted|partial|unsupported|failed", "source": "wah_probe|header|image_header",
 "fields": {"codec", "codecTag", "profile", "width", "height", "fps": "24000/1001", "durationSeconds",
            "durationFrames", "startTimecode", "audioCodec", "audioChannels", "audioSampleRate",
            "cameraModel", "cameraSerial", "reelName"},
 "segments"?: 3, "sequence"?: {"frames", "firstFrame", "lastFrame"}, "sidecar"?: {...}, "error"?: "..."}
```

**`format`** comes from the file's own bytes:

| Kind | Formats |
|---|---|
| Video and RAW | `r3d`, `braw`, `crm`, `quicktime`, `mp4`, `mxf`, `arriraw` |
| Audio | `wav`, `aiff`, `mp3`, `flac` |
| Stills and frames | `dng`, `tiff`, `exr`, `dpx`, `jpeg`, `png`, `heic` |
| Not recognised | `unknown` |

**`status`:**
- `extracted`: measured technical metadata (from ffprobe or an image header)
- `partial`: only fields from sidecars or the clip name
- `unsupported`: a RAW or unknown format that nothing could read
- `failed`: a normal format that didn't probe

The current R3D binary header isn't publicly documented, so it isn't parsed.
ffprobe reads original RED ONE (`RED1`) files, and newer RED files get the reel
from the clip name and any fields found in the `.RMD`. Full RAW metadata will
come from the vendor SDKs.

**ffprobe** is built by `scripts/ffprobe/build-ffprobe.sh` (see its README).
The helper looks for it in this order:
1. `--ffprobe`
2. next to the `wah-copyd` executable (how the launcher bundles it)
3. `.build/ffprobe/ffprobe` (development)
4. `PATH`

Without it, video and audio records are `failed` with
`error: "ffprobe not available"`.

> The sections below describe the engine and library format inherited from the
> Offload app. Where they mention UI, they refer to the archived GUI.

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

### Schema compatibility (rollbacks)

The launcher can roll a Mac back to an older build, so an older `wah-copyd` may
open a `library.sqlite` that a newer one already migrated. GRDB skips applied
migrations it doesn't know (it doesn't throw), so the older helper simply runs
against the newer schema. The `schemaCompat` table (migration `v10`) says
whether that is safe: `minReaderLevel` is the lowest reader level that can use
the store, and each binary has its own reader level (`Migrations.readerLevel`,
currently 3). Before migrating, the helper reads the marker read-only. If the
store needs a higher level, it prints `fatal` with code
`store_newer_than_helper`, exits 1, and leaves the store, job queue and spool
exactly as they were, so the newer build can pick them up again.

Rule for every new migration (also at the top of `Migrations.swift`):

- **Additive changes don't bump the marker.** A new table, a nullable column, a
  column with a DEFAULT, or an index. Older helpers ignore them, and rows they
  insert get NULL or the default, which newer code must accept.
- **Breaking changes bump it.** Renaming or dropping a table or column, a NOT
  NULL column without a default, a narrower CHECK, or changing what existing
  data means. Call `Migrations.requireReaderLevel(N, by: "<id>", db)` in the
  migration and raise `Migrations.readerLevel` to `N` in the same change.

Builds from before `v10` don't check the marker, so the safe rollback floor is
the first build that includes it.

## ASC-MHL note

Every finished offload job (completed or failed), except with verify mode
`none`, writes an [ASC-MHL](https://github.com/ascmitc/mhl)
generation manifest (`ascmhl/NNNN_<dest>_<timestamp>.mhl`) to each destination
root, listing every file verified there with its relative path, size, hashes and
hash date. When some files failed, the destination stays `failed` but still gets
a generation for the files that did verify (none if nothing verified); a retry
that verifies the rest writes the next generation with every file —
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
  compute xxh3, MD5, SHA-1, SHA-256, and/or C4 per file; see "Verify modes".
- **ASC-MHL v2 manifests** at every destination (for the files verified there), plus a legacy MHL v1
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
