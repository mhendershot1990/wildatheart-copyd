#!/usr/bin/env python3
"""Drive the real wah-copyd from a terminal, for hands-on testing (dev-docs/12, phase 2).

Standard library only. Every run uses its own helper state folder (--home, default
/tmp/wah-try/home), so it never touches the launcher's real queue.

  try-offload.py copy SOURCE DEST [DEST ...] [--plan FILE] [--paranoid] [--reports pdf,csv,ale]
                                             [--kill-after-bytes N]
  try-offload.py resume [JOB_ID]        restart the helper and resume a killed/paused job
  try-offload.py verify JOB_ID          re-hash every verified copy of an earlier job
  try-offload.py report JOB_ID [--formats pdf,csv,ale]
  try-offload.py status | jobs

--kill-after-bytes kills the helper with SIGKILL once that many bytes are copied, to test
crash recovery; follow it with `resume`.
"""

from __future__ import annotations

import argparse
import json
import os
import queue
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DEFAULT_BIN = REPO / ".build" / "release" / "wah-copyd"
FINAL_STATES = {"completed", "failed", "cancelled"}


class Helper:
    """One wah-copyd process: requests by id, events on a queue."""

    def __init__(self, binary: Path, home: Path, ffprobe: Path | None) -> None:
        args = [str(binary), "--home", str(home), "--no-volume-watch"]
        if ffprobe:
            args += ["--ffprobe", str(ffprobe)]
        self.proc = subprocess.Popen(
            args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        self.events: queue.Queue[dict] = queue.Queue()
        self.replies: dict[int, queue.Queue[dict]] = {}
        self.next_id = 0
        self.lock = threading.Lock()
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=self._stderr, daemon=True).start()

    def _read(self) -> None:
        assert self.proc.stdout
        for line in self.proc.stdout:
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if "id" in msg and msg["id"] in self.replies:
                self.replies[msg["id"]].put(msg)
            else:
                self.events.put(msg)
        self.events.put({"event": "_exited"})

    def _stderr(self) -> None:
        assert self.proc.stderr
        for line in self.proc.stderr:
            if os.environ.get("TRY_VERBOSE"):
                print(f"  [stderr] {line.rstrip()}", file=sys.stderr)

    def request(self, cmd: str, params: dict | None = None, timeout: float = 900) -> dict:
        with self.lock:
            self.next_id += 1
            rid = self.next_id
            self.replies[rid] = queue.Queue()
        assert self.proc.stdin
        self.proc.stdin.write(json.dumps({"id": rid, "cmd": cmd, "params": params or {}}) + "\n")
        self.proc.stdin.flush()
        reply = self.replies[rid].get(timeout=timeout)
        if not reply.get("ok"):
            err = reply.get("error", {})
            raise SystemExit(f"{cmd} failed: {err.get('code')}: {err.get('message')}")
        return reply.get("result", {})

    def wait_ready(self) -> dict:
        while True:
            ev = self.events.get(timeout=60)
            if ev.get("event") == "ready":
                return ev
            if ev.get("event") in ("fatal", "_exited"):
                raise SystemExit(f"helper did not start: {ev}")

    def kill(self) -> None:
        self.proc.send_signal(signal.SIGKILL)
        self.proc.wait()

    def shutdown(self) -> None:
        try:
            self.request("shutdown", timeout=30)
        except Exception:  # noqa: BLE001 - best effort on the way out
            pass
        self.proc.wait(timeout=30)


def gb(n: int) -> str:
    return f"{n / 1e9:.2f} GB"


class Watch:
    """Follows one job's events until it settles; collects what the summary needs."""

    def __init__(self, job_id: str, want_metadata: bool, want_reports: bool) -> None:
        self.job_id, self.state = job_id, ""
        self.want_metadata, self.want_reports = want_metadata, want_reports
        self.failures: list[dict] = []
        self.resumed: list[tuple[str, int]] = []
        self.done = self.total = 0
        self.extra: dict[str, object] = {}

    def settled(self) -> bool:
        if self.state not in FINAL_STATES:
            return False
        if self.state == "cancelled":
            return True
        need = ["transferLogPath"]
        need += ["metadataPath"] if self.want_metadata else []
        need += ["reports"] if self.want_reports else []
        return all(k in self.extra for k in need)

    def handle(self, ev: dict) -> None:
        if ev.get("jobId") not in (None, self.job_id):
            return
        kind = ev.get("event")
        if kind == "progress":
            self.done = ev.get("bytesDone", self.done)
            self.total = ev.get("bytesTotal", self.total) or self.total
            line = f"\r  {gb(self.done)}" + (f" / {gb(self.total)}" if self.total else "")
            print(line + f"  files {ev.get('filesDone', '?')}", end="", flush=True)
        elif kind == "fileFinished":
            self._file(ev)
        elif kind == "jobState":
            self.state = ev.get("state", self.state)
            print(f"\n  state: {self.state}")
        elif kind == "jobCompleted":
            self.extra["transferLogPath"] = ev.get("transferLogPath")
        elif kind == "metadataReady":
            self.extra["metadataPath"] = ev.get("metadataPath")
            self.extra["metadataCounts"] = ev.get("counts")
        elif kind == "reportsReady":
            self.extra["reports"] = ev.get("reports")
        elif kind in ("volumeRemoved", "memoryPressure", "internalError"):
            print(f"\n  {kind}: {json.dumps({k: v for k, v in ev.items() if k != 'event'})}")

    def _file(self, ev: dict) -> None:
        if ev.get("resumedFromOffset"):
            self.resumed.append((ev.get("path", "?"), ev["resumedFromOffset"]))
        if not ev.get("success", True):
            self.failures.append(ev)
            print(f"\n  FAILED {ev.get('path')}: {ev.get('failureKind')} {ev.get('error', '')}")


def follow(helper: Helper, watch: Watch, kill_after: int | None) -> bool:
    """Returns False if we killed the helper on purpose."""
    while not watch.settled():
        ev = helper.events.get()
        if ev.get("event") == "_exited":
            raise SystemExit("\nhelper exited unexpectedly (run with TRY_VERBOSE=1 for stderr)")
        watch.handle(ev)
        if kill_after and watch.done >= kill_after:
            print(f"\n  killing wah-copyd (SIGKILL) at {gb(watch.done)} — now run: resume")
            helper.kill()
            return False
    return True


def failed_from_log(path: object) -> list[dict]:
    """Failed file lines from a transfer log (verify jobs report failures only there)."""
    if not isinstance(path, str) or not os.path.exists(path):
        return []
    with open(path) as log:
        lines = (json.loads(line) for line in log if line.strip())
        return [ln for ln in lines if "path" in ln and ln.get("state") == "failed"]


def summarize(helper: Helper, watch: Watch) -> None:
    job = helper.request("job", {"jobId": watch.job_id})
    print(f"\njob {watch.job_id}: {job.get('state')}")
    print(f"  files {job.get('filesDone')}/{job.get('filesTotal')}, {gb(job.get('bytesDone') or 0)}")
    for path, offset in watch.resumed:
        print(f"  resumed {path} from byte {offset:,}")
    for f in watch.failures or failed_from_log(watch.extra.get("transferLogPath")):
        print(f"  failed  {f.get('path')}: {f.get('failureKind') or f.get('error')}")
    for dest in job.get("destinations", []):
        print(f"  destination {dest.get('rootPath')}: {dest.get('status')}")
    for key in ("transferLogPath", "metadataPath", "metadataCounts"):
        if key in watch.extra:
            print(f"  {key}: {watch.extra[key]}")
    for r in watch.extra.get("reports") or []:  # type: ignore[union-attr]
        print(f"  report {r.get('format')}: {r.get('path')}")


def cmd_copy(helper: Helper, a: argparse.Namespace) -> None:
    scan = helper.request("scan", {"source": a.source})
    print(f"scan: {scan.get('fileCount')} files, {gb(scan.get('totalBytes') or 0)}, "
          f"{scan.get('clipCount')} clips, vendor={scan.get('vendor')}, kinds={scan.get('kinds')}")
    params: dict = {"source": a.source, "destinations": a.dest, "label": a.label,
                    "verifyMode": "paranoid" if a.paranoid else "standard"}
    if a.plan:
        params["planPath"] = os.path.abspath(a.plan)
    if a.reports:
        params["reports"] = a.reports.split(",")
    job = helper.request("startJob", params)
    print(f"job {job['jobId']} started" + (f", plan {job.get('plan')}" if a.plan else ""))
    watch = Watch(job["jobId"], want_metadata=True, want_reports=bool(a.reports))
    if follow(helper, watch, a.kill_after_bytes):
        summarize(helper, watch)


def cmd_resume(helper: Helper, ready: dict, a: argparse.Namespace) -> None:
    job_id = a.job_id or next(iter(ready.get("recoveredJobIds") or []), None)
    if not job_id:
        raise SystemExit("no recovered job to resume; pass a JOB_ID")
    print(f"recovered: {ready.get('recoveredJobIds')}, resuming {job_id}")
    helper.request("resume", {"jobId": job_id})
    watch = Watch(job_id, want_metadata=True, want_reports=False)
    follow(helper, watch, None)
    summarize(helper, watch)


def cmd_new_job(helper: Helper, cmd: str, a: argparse.Namespace) -> None:
    job = helper.request(cmd, {"jobId": a.job_id})
    print(f"{cmd} job {job['jobId']} started")
    watch = Watch(job["jobId"], want_metadata=False, want_reports=False)
    follow(helper, watch, None)
    summarize(helper, watch)


def parse() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--bin", type=Path, default=DEFAULT_BIN)
    p.add_argument("--home", type=Path, default=Path("/tmp/wah-try/home"))
    p.add_argument("--ffprobe", type=Path, default=None, help="default: the LGPL build next to the repo")
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("copy")
    c.add_argument("source")
    c.add_argument("dest", nargs="+")
    c.add_argument("--label", default="try-offload")
    c.add_argument("--plan")
    c.add_argument("--paranoid", action="store_true")
    c.add_argument("--reports", help="comma list: pdf,csv,ale")
    c.add_argument("--kill-after-bytes", type=int)
    r = sub.add_parser("resume")
    r.add_argument("job_id", nargs="?")
    for name in ("verify", "report"):
        s = sub.add_parser(name)
        s.add_argument("job_id")
        if name == "report":
            s.add_argument("--formats", default="pdf,csv,ale")
    sub.add_parser("status")
    sub.add_parser("jobs")
    return p.parse_args()


def default_ffprobe() -> Path | None:
    for base in (REPO, REPO.parent / "copy-manager"):
        candidate = base / ".build" / "ffprobe" / "ffprobe"
        if candidate.exists():
            return candidate
    return None


def main() -> None:
    a = parse()
    if not a.bin.exists():
        raise SystemExit(f"{a.bin} not found; build it: swift build -c release --product wah-copyd")
    a.home.mkdir(parents=True, exist_ok=True)
    helper = Helper(a.bin, a.home, a.ffprobe or default_ffprobe())
    ready = helper.wait_ready()
    started = time.monotonic()
    try:
        if a.cmd == "copy":
            cmd_copy(helper, a)
        elif a.cmd == "resume":
            cmd_resume(helper, ready, a)
        elif a.cmd == "verify":
            cmd_new_job(helper, "verify", a)
        elif a.cmd == "report":
            res = helper.request("report", {"jobId": a.job_id, "formats": a.formats.split(",")})
            for r in res.get("reports", []):
                print(f"{r.get('format')}: {r.get('path')}  sha256={r.get('sha256', '')[:12]}…")
        else:
            print(json.dumps(helper.request(a.cmd, {}), indent=2))
    finally:
        if helper.proc.poll() is None:
            helper.shutdown()
    print(f"({time.monotonic() - started:.1f} s)")


if __name__ == "__main__":
    main()
