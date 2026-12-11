# wah-copyd memory stress test

Reproduces the large-job memory check from milestone M2.

```sh
swift build -c release --product wah-copyd
W=$(mktemp -d)
python3 scripts/stress/gen_card.py "$W/card" 250000 2      # 250k small files + 2 × 3 GB (~7 GB)
python3 scripts/stress/stress.py "$W" "$PWD/.build/release/wah-copyd"
```

It reports the scan time, how long `status` takes to answer while a job is
being created, the copy time, peak RSS (sampled every 0.5 s) and macOS's
`peak memory footprint` (from `/usr/bin/time -l`). It needs about 21 GB free:
the card plus two destinations.

Reference results (M2, Apple silicon, 64 GB, internal SSD):

| | before M2 | after M2 |
|---|---|---|
| peak memory footprint | 6.7 GB | 253 MB |
| `status` latency during `startJob` | 36 s | 0 s |
