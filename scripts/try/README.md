# try-offload: hands-on testing of wah-copyd

Drives the real helper from a terminal (phase 2 of `wildatheart/dev-docs/12-local-test-plan.md`).
Standard-library Python 3; uses its own state folder (`--home`, default `/tmp/wah-try/home`), so the
launcher's real queue is never touched. Build first: `swift build -c release --product wah-copyd`.

| Test | Command |
|---|---|
| Two-destination offload + reports | `scripts/try/try-offload.py copy CARD /tmp/wah-try/A /tmp/wah-try/B --reports pdf,csv,ale` |
| Crash + resume | `… copy CARD A B --kill-after-bytes 2000000000`, then `scripts/try/try-offload.py resume` (files over 256 MB resume mid-file; the summary lists `resumed <file> from byte N`) |
| Source changed mid-copy | start a `copy` of a large card, then in another terminal `touch` or append to a source file that hasn't been copied yet; that file fails with `source_changed` |
| Corruption caught | change a byte in a destination copy, then `scripts/try/try-offload.py verify JOB_ID` |
| Paranoid verify | add `--paranoid` to `copy` |
| Copy plan | `… copy CARD A B --plan scripts/try/plan.example.ndjson` (edit paths to match your card; see README "Copy plans") |
| Reports for an old job | `scripts/try/try-offload.py report JOB_ID` |
| Queue / recent jobs | `scripts/try/try-offload.py status` · `jobs` |

`TRY_VERBOSE=1` prints the helper's stderr. ffprobe defaults to the repo's LGPL build in
`.build/ffprobe/` (pass `--ffprobe` to override).
