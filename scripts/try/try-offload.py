#!/usr/bin/env python3
"""try-offload: drive the real wah-copyd from the terminal (test tool T1).

Speaks wah-copyd/1 (JSON lines over stdio; see README "Protocol"). Every
subcommand starts the helper with a persistent --home, does its work and shuts
the helper down again, so jobs, hashes and reports survive between runs exactly
as they do under the launcher.

    try-offload.py scan   <src>
    try-offload.py plan   <src> -o plan.ndjson [--skip '*.JPG'] [--route '*.WAV=01_ORIGINALS/AUDIO'] [--default-folder F]
    try-offload.py offload <src> --dest A --dest B [--plan plan.ndjson] [--hash md5,sha256]
                          [--verify none|paranoid] [--reports pdf,csv,ale] [--kill-after-bytes 1G] [--overwrite]
                          [--modify-source REL [--modify-after-files N]]
    try-offload.py resume [jobId ...]     # resume paused/recovered jobs (all of them without ids)
    try-offload.py retry  <jobId>
    try-offload.py verify <jobId | dest folder>   # re-hash a job's copies, or check a folder's ascmhl/
    try-offload.py report <jobId> [--pdf] [--csv] [--ale] [--out DIR] [--next-to-mhl]
    try-offload.py jobs | status | job <jobId> | cancel <jobId> | probe <jobId>

Python 3 stdlib only. Run from anywhere; the helper defaults to this repo's
.build/release/wah-copyd (override with --bin or WAH_COPYD).
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
import queue
import re
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DEFAULT_BIN = REPO / ".build" / "release" / "wah-copyd"
DEFAULT_HOME = Path(os.environ.get("TMPDIR", "/tmp")) / "wah-try" / "home"
TTY = sys.stdout.isatty()


# --------------------------------------------------------------------------- helpers

def human(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(n) < 1024 or unit == "TB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.2f} {unit}"
        n /= 1024
    return str(n)


def parse_size(text: str) -> int:
    m = re.fullmatch(r"\s*([\d.]+)\s*([KMGT]?)i?B?\s*", text, re.I)
    if not m:
        raise argparse.ArgumentTypeError(f"bad size {text!r} (e.g. 500M, 2G)")
    mult = {"": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}[m.group(2).upper()]
    return int(float(m.group(1)) * mult)


def say(msg: str = "") -> None:
    if TTY:
        sys.stdout.write("\r\033[K")
    print(msg, flush=True)


class CopydError(Exception):
    def __init__(self, cmd: str, error: dict):
        super().__init__(f"{cmd}: {error.get('code')}: {error.get('message')}")
        self.code = error.get("code")


class Copyd:
    """One wah-copyd process. Responses are matched by id; events go to a queue."""

    def __init__(self, binary: Path, home: Path, log: Path | None, extra: list[str]):
        home.mkdir(parents=True, exist_ok=True)
        self.stderr_path = log or home.parent / "wah-copyd.stderr.log"
        self.raw_log = None
        args = [str(binary), "--home", str(home), *extra]
        self.proc = subprocess.Popen(
            args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=open(self.stderr_path, "a"), text=True, bufsize=1,
            start_new_session=True,  # Ctrl-C goes to us; we decide how the helper stops
        )
        self.events: queue.Queue = queue.Queue()
        self.responses: dict[int, dict] = {}
        self.cond = threading.Condition()
        self.next_id = 0
        self.ready: dict | None = None
        threading.Thread(target=self._read, daemon=True).start()
        self.ready = self.wait_event(lambda e: e.get("event") in ("ready", "fatal"), 60)
        if self.ready.get("event") == "fatal":
            raise SystemExit(f"wah-copyd fatal: {json.dumps(self.ready)}")

    def _read(self) -> None:
        for line in self.proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if self.raw_log:
                self.raw_log.write(line + "\n")
                self.raw_log.flush()
            if "id" in msg and "event" not in msg:
                with self.cond:
                    self.responses[msg["id"]] = msg
                    self.cond.notify_all()
            else:
                self.events.put(msg)
        self.events.put({"event": "_exited", "code": self.proc.wait()})

    def wait_event(self, pred, timeout: float) -> dict:
        deadline = time.time() + timeout
        while True:
            try:
                e = self.events.get(timeout=max(0.05, deadline - time.time()))
            except queue.Empty:
                raise SystemExit(f"timed out waiting for an event (stderr: {self.stderr_path})")
            if e.get("event") == "_exited":
                raise SystemExit(f"wah-copyd exited with {e['code']} (stderr: {self.stderr_path})")
            if pred(e):
                return e

    def request(self, cmd: str, timeout: float = 600, **params) -> dict:
        with self.cond:
            self.next_id += 1
            rid = self.next_id
        self.proc.stdin.write(json.dumps({"id": rid, "cmd": cmd, "params": params}) + "\n")
        self.proc.stdin.flush()
        with self.cond:
            if not self.cond.wait_for(lambda: rid in self.responses or self.proc.poll() is not None, timeout):
                raise SystemExit(f"{cmd}: no response after {timeout}s")
            msg = self.responses.pop(rid, None)
        if msg is None:
            raise SystemExit(f"{cmd}: wah-copyd exited (stderr: {self.stderr_path})")
        if not msg.get("ok"):
            raise CopydError(cmd, msg.get("error", {}))
        return msg.get("result", {})

    def shutdown(self) -> None:
        if self.proc.poll() is not None:
            return
        try:
            self.request("shutdown", timeout=60)
        except (SystemExit, CopydError, BrokenPipeError):
            pass
        try:
            self.proc.wait(60)
        except subprocess.TimeoutExpired:
            self.proc.terminate()

    def kill(self) -> None:
        """SIGKILL: a crash, not a shutdown (no pause, no flush beyond its checkpoints)."""
        os.kill(self.proc.pid, signal.SIGKILL)
        self.proc.wait()


# --------------------------------------------------------------------------- following jobs

class Follower:
    """Prints live progress for some jobs until each settles (or pauses/cancels)."""

    def __init__(self, c: Copyd, jobs: list[dict], args):
        self.c, self.args = c, args
        self.jobs = {j["jobId"]: dict(j) for j in jobs}
        self.done: dict[str, dict] = {}          # jobId -> jobCompleted / terminal jobState
        self.meta: dict[str, dict] = {}
        self.reports: dict[str, dict] = {}
        self.failures: list[dict] = []
        self.resumed: list[dict] = []
        self.files_finished = 0
        self.t0 = time.time()
        self.bytes0 = {j: d.get("bytesDone", 0) for j, d in self.jobs.items()}
        self.last_draw = 0.0
        self.modified = False

    def draw(self, force=False) -> None:
        now = time.time()
        if not force and now - self.last_draw < 0.25:
            return
        self.last_draw = now
        parts = []
        for jid, j in self.jobs.items():
            total, done = j.get("bytesTotal") or 0, j.get("bytesDone") or 0
            pct = 100 * done / total if total else 0
            rate = (done - self.bytes0[jid]) / max(0.001, now - self.t0)
            parts.append(f"{j.get('label', jid[:8])} {j.get('state', '?')} {pct:5.1f}% "
                         f"{human(done)}/{human(total)} files {j.get('filesDone', 0)}/{j.get('filesTotal', '?')} "
                         f"{human(rate)}/s")
        line = " | ".join(parts)
        if TTY:
            sys.stdout.write("\r\033[K" + line[: os.get_terminal_size().columns - 1])
            sys.stdout.flush()
        elif force or now - getattr(self, "_last_plain", 0) > 5:
            self._last_plain = now
            print(line, flush=True)

    def maybe_kill(self) -> bool:
        limit = self.args.kill_after_bytes if hasattr(self.args, "kill_after_bytes") else None
        if not limit:
            return False
        done = sum(j.get("bytesDone") or 0 for j in self.jobs.values())
        if done < limit:
            return False
        say(f"!! --kill-after-bytes reached ({human(done)}): SIGKILL wah-copyd pid {self.c.proc.pid}")
        self.c.kill()
        return True

    def maybe_modify(self) -> None:
        rel = getattr(self.args, "modify_source", None)
        if not rel or self.modified or self.files_finished < self.args.modify_after_files:
            return
        self.modified = True
        path = Path(self.args.source) / rel
        with open(path, "ab") as f:
            f.write(b"\0")
        say(f"!! --modify-source: appended 1 byte to {path} after {self.files_finished} file(s)")

    def run(self) -> str:
        """Returns 'settled', 'paused', 'killed' or 'interrupted'."""
        wait_meta = {j for j, d in self.jobs.items() if d.get("mode") in ("offload", "index")}
        want_reports = set()
        if getattr(self.args, "reports", None):
            want_reports = set(self.jobs)
        settle_deadline = None
        try:
            while True:
                pending_jobs = [j for j in self.jobs if j not in self.done]
                if not pending_jobs:
                    meta_pending = [j for j in wait_meta if j not in self.meta
                                    and (self.done[j].get("filesDone") or 0) > 0
                                    and self.done[j].get("event") == "jobCompleted"]
                    rep_pending = [j for j in want_reports if j not in self.reports
                                   and self.done[j].get("event") == "jobCompleted"]
                    if not meta_pending and not rep_pending:
                        self.draw(force=True)
                        say()
                        return "settled" if all(d.get("event") == "jobCompleted" for d in self.done.values()) else "paused"
                    settle_deadline = settle_deadline or time.time() + self.args.settle_timeout
                    if time.time() > settle_deadline:
                        say(f"!! gave up waiting for metadata/reports after {self.args.settle_timeout}s")
                        return "settled"
                try:
                    e = self.c.events.get(timeout=0.25)
                except queue.Empty:
                    self.draw()
                    continue
                if self.handle(e) == "killed":
                    return "killed"
                self.maybe_modify()
                if self.maybe_kill():
                    return "killed"
                self.draw()
        except KeyboardInterrupt:
            say("^C: pausing (wah-copyd shutdown pauses running jobs; resume with `resume`)")
            return "interrupted"

    def handle(self, e: dict) -> str | None:
        ev, jid = e.get("event"), e.get("jobId")
        if ev == "_exited":
            say(f"!! wah-copyd exited with {e['code']} (stderr: {self.c.stderr_path})")
            for j in self.jobs:
                self.done.setdefault(j, {"event": "exited"})
            return "killed"
        if ev == "jobAccepted" and jid not in self.jobs and getattr(self.args, "follow_new", False):
            self.jobs[jid] = dict(e)
            self.bytes0[jid] = 0
        if jid not in self.jobs:
            return None
        j = self.jobs[jid]
        if ev == "progress":
            j["bytesDone"], j["filesDone"] = e["bytesDone"], e["filesDone"]
        elif ev == "jobState":
            j["state"] = e["state"]
            say(f"[{jid[:8]}] state -> {e['state']}" + (f" ({e['errorSummary']})" if e.get("errorSummary") else ""))
            if e["state"] in ("paused", "cancelled"):
                self.done[jid] = e
        elif ev == "fileFinished":
            self.files_finished += 1
            if e.get("resumedFromOffset"):
                self.resumed.append(e)
                say(f"[{jid[:8]}] resumed {e['path']} from byte {e['resumedFromOffset']:,} of {e['size']:,}")
            if e.get("notes"):
                say(f"[{jid[:8]}] note {e['path']}: {e['notes']}")
            if not e.get("success"):
                self.failures.append(e)
                bad = [f"{d['rootPath']}: {d['error']}" for d in e.get("destinations", []) if d.get("error")]
                say(f"[{jid[:8]}] FAILED {e['path']} attempt {e.get('attempt')} "
                    f"{e.get('failureKind', '')}: {e.get('error', '')} {'; '.join(bad)}")
            elif getattr(self.args, "verbose", False):
                say(f"[{jid[:8]}] ok {e['path']} xxh64={e.get('source', {}).get('xxh64')}")
        elif ev == "jobCompleted":
            j.update({k: e[k] for k in ("bytesDone", "filesDone", "bytesTotal", "filesTotal") if k in e})
            j["state"] = e.get("state")
            self.done[jid] = e
        elif ev == "metadataReady":
            self.meta[jid] = e
            say(f"[{jid[:8]}] metadata: {e.get('counts')} -> {e.get('metadataPath')}")
        elif ev == "reportsReady":
            self.reports[jid] = e
        elif ev == "volumeRemoved":
            say(f"[{jid[:8]}] volume removed: {e}")
        elif ev == "autoResumed":
            say(f"[{jid[:8]}] auto-resumed")
        elif ev == "internalError":
            say(f"!! internalError: {e.get('message')}")
        return None


def summarize(c: Copyd, f: Follower) -> int:
    """Prints a per-job summary; returns a shell exit code."""
    rc = 0
    elapsed = time.time() - f.t0
    for jid in f.jobs:
        try:
            d = c.request("job", jobId=jid)
        except CopydError as err:
            say(f"{jid}: {err}")
            rc = 1
            continue
        end = f.done.get(jid, {})
        say("=" * 78)
        say(f"job {jid}  [{d['label']}]  mode={d['mode']}  state={d['state'].upper()}")
        say(f"  source  {d['sourcePath']}")
        moved = d["bytesDone"] - f.bytes0.get(jid, 0)
        say(f"  files   {d['filesDone']}/{d['filesTotal']}   bytes {human(d['bytesDone'])}/{human(d['bytesTotal'])}"
            f"   this run {human(moved)} in {elapsed:.1f}s ({human(moved / max(elapsed, .001))}/s)")
        say(f"  hashes  {','.join(d['hashAlgos'])}   verify {d['verifyMode']}   retries {d['maxRetries']}"
            f"   overwrite {'yes' if d.get('overwrite') else 'no'}")
        if d.get("errorSummary"):
            say(f"  error   {d['errorSummary']}")
        for dest in d.get("destinations", []):
            mhl = sorted(Path(dest["rootPath"]).rglob("ascmhl/*.mhl")) if d["mode"] == "offload" else []
            say(f"  dest    {dest['rootPath']}  {dest['status']}" + (f"  mhl: {len(mhl)} ({', '.join(str(m.relative_to(dest['rootPath'])) for m in mhl[:4])}{' …' if len(mhl) > 4 else ''})" if mhl else ""))
        log = end.get("transferLogPath")
        if log and Path(log).exists():
            footer, failed_lines = None, []
            with open(log) as fh:
                for line in fh:
                    obj = json.loads(line)
                    if "summary" in obj:
                        footer = obj["summary"]
                    elif obj.get("path") and obj.get("state") == "failed":
                        failed_lines.append(obj)
            say(f"  log     {log}")
            say(f"  summary {footer}")
            for fl in failed_lines[:20]:
                say(f"  FAILED  {fl['path']}  {fl.get('failureKind', '')}  {fl.get('error', '')}")
        if f.resumed:
            say(f"  resumed {len(f.resumed)} file(s) mid-file: " + ", ".join(
                f"{r['path']}@{r['resumedFromOffset']:,}" for r in f.resumed if r['jobId'] == jid))
        if jid in f.meta:
            say(f"  meta    {f.meta[jid].get('metadataPath')}  {f.meta[jid].get('counts')}")
        if jid in f.reports:
            print_reports(f.reports[jid])
        if d["state"] != "completed":
            rc = 1
    return rc


def print_reports(r: dict) -> None:
    for item in r.get("reports", []):
        tb = f" [{item['targetBase']}]" if item.get("targetBase") else ""
        say(f"  report  {item['format']:3} {item['scope']}{tb}  {human(item['bytes'])}  {item['path']}")
    for err in r.get("errors", []) or []:
        say(f"  report  ERROR {err}")


# --------------------------------------------------------------------------- subcommands

def open_copyd(args) -> Copyd:
    binary = Path(args.bin)
    if not binary.exists():
        raise SystemExit(f"{binary} not found: swift build -c release --product wah-copyd")
    extra = ["--no-volume-watch"] if args.no_volume_watch else []
    if args.ffprobe:
        extra += ["--ffprobe", args.ffprobe]
    c = Copyd(binary, Path(args.home), Path(args.stderr) if args.stderr else None, extra)
    if args.raw:
        c.raw_log = open(args.raw, "a")
    r = c.ready
    if r.get("recoveredJobIds") or r.get("requeuedJobIds"):
        say(f"ready: recovered (paused) {r.get('recoveredJobIds')}  requeued {r.get('requeuedJobIds')}")
    return c


def cmd_scan(c: Copyd, args) -> int:
    t = time.time()
    r = c.request("scan", source=os.path.abspath(args.source))
    say(f"scanned in {time.time() - t:.1f}s")
    say(json.dumps(r, indent=2))
    return 0


def copy_entry(path: str, folder: str | None, dests: list[str]) -> dict:
    target = f"{folder}/{path}" if folder else path
    return {"path": path, "action": "copy", "targets": {os.path.abspath(d): target for d in dests}}


def cmd_plan(c: Copyd, args) -> int:
    r = c.request("scan", source=os.path.abspath(args.source))
    routes = []
    for spec in args.route:
        glob, _, folder = spec.partition("=")
        routes.append((glob, folder))
    counts: dict[str, int] = {}
    with open(r["manifestPath"]) as src, open(args.output, "w") as out:
        for line in src:
            obj = json.loads(line)
            path = obj.get("path")
            if not path or "size" not in obj:
                continue
            name = path.rsplit("/", 1)[-1]
            entry = None
            if any(fnmatch.fnmatch(name.lower(), g.lower()) for g in args.skip):
                entry = {"path": path, "action": "skip"}
            else:
                for glob, folder in routes:
                    if fnmatch.fnmatch(name.lower(), glob.lower()):
                        entry = copy_entry(path, folder, args.dest)
                        break
            if entry is None:
                folder = args.default_folder
                entry = copy_entry(path, folder, args.dest)
            copied = entry["action"] == "copy"
            key = f"copy -> {folder or 'destination root'}" if copied else entry["action"]
            counts[key] = counts.get(key, 0) + 1
            out.write(json.dumps(entry) + "\n")
    say(f"plan for {r['fileCount']} files written to {args.output}")
    for k, v in sorted(counts.items()):
        say(f"  {v:6}  {k}")
    return 0


def cmd_offload(c: Copyd, args) -> int:
    params = {
        "source": os.path.abspath(args.source),
        "destinations": [os.path.abspath(d) for d in args.dest],
        "label": args.label or Path(args.source).name,
        "verifyMode": args.verify,
        "maxRetries": args.max_retries,
        # Files already at a target path are refused unless asked for.
        "overwrite": args.overwrite,
    }
    if args.hash:
        params["hashAlgos"] = [h for h in args.hash.split(",") if h]
    if args.plan:
        params["planPath"] = os.path.abspath(args.plan)
    if args.reports:
        params["reports"] = args.reports.split(",")
    if args.external_ref:
        params["externalRef"] = args.external_ref
    if args.mode:
        params["mode"] = args.mode
        if args.mode == "index":
            params["destinations"] = []
    say(f"scan: {json.dumps(c.request('scan', source=params['source']))}")
    t = time.time()
    job = c.request("startJob", **params)
    say(f"startJob {job['jobId']} ({time.time() - t:.1f}s): {human(job['bytesTotal'])} in {job['filesTotal']} files"
        + (f"  plan {job.get('plan')}" if job.get("plan") else ""))
    return follow(c, [job], args)


def follow(c: Copyd, jobs: list[dict], args) -> int:
    f = Follower(c, jobs, args)
    outcome = f.run()
    if outcome == "killed":
        say("helper killed mid-copy. Continue with:  try-offload.py resume " + " ".join(f.jobs))
        return 3
    if outcome == "interrupted":
        c.shutdown()
        say("paused. Continue with:  try-offload.py resume " + " ".join(f.jobs))
        return 130
    return summarize(c, f)


def cmd_resume(c: Copyd, args) -> int:
    ids = args.job_ids
    if not ids:
        ids = list(c.ready.get("recoveredJobIds") or [])
        ids += [j["jobId"] for j in c.request("jobs", limit=50)["jobs"]
                if j["state"] in ("paused", "suspended") and j["jobId"] not in ids]
        ids += [j for j in c.ready.get("requeuedJobIds") or [] if j not in ids]
    if not ids:
        say("nothing to resume")
        return 0
    jobs = []
    for jid in ids:
        d = c.request("job", jobId=jid)
        if d["state"] in ("paused", "suspended"):
            d = c.request("resume", jobId=jid)
            say(f"resumed {jid}")
        jobs.append(d)
    return follow(c, jobs, args)


def cmd_retry(c: Copyd, args) -> int:
    return follow(c, [c.request("retry", jobId=args.job_id)], args)


def cmd_verify(c: Copyd, args) -> int:
    target = args.target
    if os.path.isdir(target):
        target = os.path.abspath(target)
        job = c.request("mhlVerify", manifestPath=target, label=f"verify {Path(target).name}")
    else:
        job = c.request("verify", jobId=target)
    say(f"verify job {job['jobId']} ({job['mode']}): {job['filesTotal']} files")
    return follow(c, [job], args)


def cmd_report(c: Copyd, args) -> int:
    formats = [f for f in ("pdf", "csv", "ale") if getattr(args, f)] or ["pdf", "csv", "ale"]
    params = {"jobId": args.job_id, "formats": formats, "nextToMHL": args.next_to_mhl}
    if args.out:
        params["outputDir"] = os.path.abspath(args.out)
    r = c.request("report", **params)
    say(f"job {r['jobId']}: {r.get('metadataRecords')} metadata records")
    print_reports(r)
    return 0 if not r.get("errors") else 1


def cmd_probe(c: Copyd, args) -> int:
    say(json.dumps(c.request("probe", jobId=args.job_id), indent=2))
    return 0


def cmd_jobs(c: Copyd, args) -> int:
    for j in c.request("jobs", limit=args.limit)["jobs"]:
        say(f"{j['jobId']}  {j['state']:10} {j['mode']:8} {j['filesDone']:>6}/{j['filesTotal']:<6} "
            f"{human(j['bytesDone']):>10}  {j['createdAt']}  {j['label']}")
    return 0


def cmd_job(c: Copyd, args) -> int:
    say(json.dumps(c.request("job", jobId=args.job_id), indent=2))
    return 0


def cmd_status(c: Copyd, args) -> int:
    say(json.dumps({"hello": c.request("hello"), "status": c.request("status")}, indent=2))
    return 0


def cmd_cancel(c: Copyd, args) -> int:
    say(json.dumps(c.request("cancel", jobId=args.job_id), indent=2))
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    p.add_argument("--bin", default=os.environ.get("WAH_COPYD", str(DEFAULT_BIN)), help="wah-copyd binary")
    p.add_argument("--home", default=os.environ.get("WAH_TRY_HOME", str(DEFAULT_HOME)),
                   help=f"helper state folder, kept between runs (default {DEFAULT_HOME}, env WAH_TRY_HOME)")
    p.add_argument("--ffprobe", help="ffprobe path (default: the helper's own lookup, incl. .build/ffprobe)")
    p.add_argument("--stderr", help="append wah-copyd stderr here (default <home>/../wah-copyd.stderr.log)")
    p.add_argument("--raw", help="append every protocol line from wah-copyd to this file")
    p.add_argument("--no-volume-watch", action="store_true")
    p.add_argument("-v", "--verbose", action="store_true", help="print every finished file")
    p.add_argument("--settle-timeout", type=float, default=600,
                   help="seconds to wait for metadata/reports after a job settles")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("scan", help="scan a card or folder (summary only)")
    s.add_argument("source")

    s = sub.add_parser("plan", help="write a copy plan (NDJSON) from a scan using simple filename rules")
    s.add_argument("source")
    s.add_argument("-o", "--output", required=True)
    s.add_argument("--dest", action="append", required=True, help="the destinations the plan will be used with")
    s.add_argument("--skip", action="append", default=[], metavar="GLOB", help="skip files matching (case-insensitive)")
    s.add_argument("--route", action="append", default=[], metavar="GLOB=FOLDER", help="copy matches into FOLDER")
    s.add_argument("--default-folder", help="target folder for everything else (default: destination root)")

    s = sub.add_parser("offload", help="copy + verify a source to destinations and follow it")
    s.add_argument("source")
    s.add_argument("--dest", action="append", required=True)
    s.add_argument("--label")
    s.add_argument("--plan", help="NDJSON copy plan (see `plan`)")
    s.add_argument("--hash", help="extra algorithms besides xxh64: xxh3,md5,sha1,sha256,c4")
    s.add_argument("--verify", choices=("none", "standard", "paranoid"), default="standard")
    s.add_argument("--max-retries", type=int, default=2)
    s.add_argument("--reports", help="pdf,csv,ale: written automatically when the job settles")
    s.add_argument("--external-ref")
    s.add_argument("--mode", choices=("offload", "index"))
    s.add_argument("--overwrite", action="store_true",
                   help="replace files already at a target path (after the new copy verifies); default: refuse them")
    s.add_argument("--kill-after-bytes", type=parse_size, metavar="SIZE",
                   help="SIGKILL the helper once this much is copied (crash test; then `resume`)")
    s.add_argument("--modify-source", metavar="REL", help="append a byte to this source file mid-copy")
    s.add_argument("--modify-after-files", type=int, default=1, metavar="N",
                   help="...after N files have finished (default 1)")

    s = sub.add_parser("resume", help="resume paused / crash-recovered jobs and follow them")
    s.add_argument("job_ids", nargs="*")
    s.add_argument("--kill-after-bytes", type=parse_size, metavar="SIZE")
    s.add_argument("--reports")

    s = sub.add_parser("retry", help="re-run only failed/unfinished files of a job")
    s.add_argument("job_id")

    s = sub.add_parser("verify", help="re-hash a job's copies (jobId) or check a folder against its ascmhl/")
    s.add_argument("target")

    s = sub.add_parser("report", help="render PDF/CSV/ALE for a finished job")
    s.add_argument("job_id")
    for fmt in ("pdf", "csv", "ale"):
        s.add_argument(f"--{fmt}", action="store_true")
    s.add_argument("--out", help="output folder (default <home>/reports/<jobId>)")
    s.add_argument("--next-to-mhl", action="store_true", help="also write into each destination's ascmhl/")

    s = sub.add_parser("probe", help="re-probe a finished job's clip metadata")
    s.add_argument("job_id")

    s = sub.add_parser("jobs", help="recent jobs")
    s.add_argument("--limit", type=int, default=20)
    sub.add_parser("status", help="hello + status")
    s = sub.add_parser("job", help="one job's detail")
    s.add_argument("job_id")
    s = sub.add_parser("cancel", help="cancel a job")
    s.add_argument("job_id")

    args = p.parse_args(argv)

    def interrupt(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)  # kill <pid> pauses like Ctrl-C
    signal.signal(signal.SIGINT, signal.default_int_handler)
    handler = globals()["cmd_" + args.cmd]
    c = open_copyd(args)
    try:
        return handler(c, args)
    except CopydError as err:
        say(f"error: {err}")
        return 2
    finally:
        c.shutdown()


if __name__ == "__main__":
    sys.exit(main())
