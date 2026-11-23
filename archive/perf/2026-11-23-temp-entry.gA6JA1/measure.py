import argparse
import os
import statistics
import subprocess
import tempfile
import time
from pathlib import Path


parser = argparse.ArgumentParser(description="Time 500 temporary file create/remove pairs.")
parser.add_argument("binary", type=Path)
parser.add_argument("parent", type=Path)
args = parser.parse_args()
binary = args.binary.resolve()
counts = {"shell": [], "native": []}
with tempfile.TemporaryDirectory(dir=args.parent, prefix="bench-") as directory:
    for mode in ("native", "shell"):
        subprocess.run([binary, mode, directory, "5"], check=True,
                       capture_output=True)
    for pair in range(5):
        for mode in (("shell", "native") if pair % 2 == 0 else ("native", "shell")):
            start = time.perf_counter()
            output = subprocess.check_output([binary, mode, directory, "500"])
            elapsed_ms = (time.perf_counter() - start) * 1000
            if output.strip() != b"500" or os.listdir(directory):
                raise RuntimeError(f"{mode} did not complete 500 create/remove pairs")
            counts[mode].append(elapsed_ms)
for mode, times in counts.items():
    print(mode, " ".join(f"{x:.2f}" for x in times),
          f"median {statistics.median(times):.2f} ms")
