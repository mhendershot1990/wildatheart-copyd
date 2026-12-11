import os, sys
root = sys.argv[1]; n = int(sys.argv[2]); big = int(sys.argv[3])
per = 1000
blob = os.urandom(4096)
for i in range(n):
    d = os.path.join(root, "DCIM", f"{i//per:04d}")
    if i % per == 0: os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, f"F{i:07d}.JPG"), "wb") as f: f.write(blob[: 1024 + (i % 3000)])
chunk = os.urandom(8 << 20)
for b in range(big):
    with open(os.path.join(root, f"BIG{b}.MOV"), "wb") as f:
        for _ in range(3 * 1024 // 8): f.write(chunk)
