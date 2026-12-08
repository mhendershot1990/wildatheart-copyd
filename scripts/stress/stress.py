import json, subprocess, sys, time, threading, os, shutil
ST, BIN = sys.argv[1], sys.argv[2]
for d in ("home", "transfer-spool", "dstA", "dstB"): shutil.rmtree(os.path.join(ST, d), ignore_errors=True)
p = subprocess.Popen(["/usr/bin/time", "-l", BIN, "--home", ST+"/home", "--no-volume-watch"],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
lines, lock = [], threading.Lock()
def reader():
    for line in p.stdout:
        with lock: lines.append((time.time(), json.loads(line)))
threading.Thread(target=reader, daemon=True).start()
def wait(pred, timeout=3600):
    t = time.time()
    while time.time() - t < timeout:
        with lock:
            for ts, m in lines:
                if pred(m): return ts, m
        time.sleep(0.05)
    raise SystemExit("timeout")
def send(i, cmd, **params):
    p.stdin.write(json.dumps({"id": i, "cmd": cmd, "params": params}) + "\n"); p.stdin.flush()
wait(lambda m: m.get("event") == "ready")
child = int(subprocess.check_output(["pgrep", "-P", str(p.pid)]).split()[0])
samples, stop = [], False
def sampler():
    while not stop:
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(child)], capture_output=True, text=True).stdout.strip()
        if out: samples.append((time.time(), int(out) // 1024))
        time.sleep(0.5)
threading.Thread(target=sampler, daemon=True).start()
t0 = time.time(); send(1, "scan", source=ST+"/card"); ts, m = wait(lambda m: m.get("id") == 1)
print(f"scan: {ts-t0:.1f}s files={m['result'].get('fileCount')}")
t0 = time.time(); send(2, "startJob", source=ST+"/card", destinations=[ST+"/dstA/A001", ST+"/dstB/A001"], label="A001")
time.sleep(0.5); t1 = time.time(); send(3, "status"); ts3, _ = wait(lambda m: m.get("id") == 3)
print(f"status latency during startJob: {ts3-t1:.2f}s")
ts, m = wait(lambda m: m.get("id") == 2); print(f"startJob (scan+insert): {ts-t0:.1f}s ok={m['ok']}")
ts, m = wait(lambda m: m.get("event") == "jobCompleted"); print(f"copy done: {ts-t0:.1f}s state={m['state']} files={m.get('filesDone')}")
stop = True
peak = max(samples, key=lambda s: s[1]); print(f"peak RSS {peak[1]} MB at +{peak[0]-samples[0][0]:.0f}s; final {samples[-1][1]} MB")
step = max(1, len(samples)//20); print("timeline MB:", [s[1] for s in samples[::step]])
p.stdin.close(); p.wait(600)
print("\n".join(l for l in p.stderr.read().splitlines() if "maximum resident" in l or "peak memory" in l))
