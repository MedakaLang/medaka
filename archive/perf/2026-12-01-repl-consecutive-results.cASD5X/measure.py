"""Measure checked VM expressions with a freshly built worker and linked standard library."""
import argparse
import csv
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def build(repo, scratch):
    library = repo / "stdlib"
    compiler = scratch / "compiler"
    shutil.copytree(repo / "compiler", compiler)
    source = Path(__file__).with_name("worker.mdk.txt").read_text()
    entry = compiler / "entries" / "time_consecutive_results.mdk"
    entry.write_text(source.replace('"@STDLIB@"', json.dumps(str(library))))
    ir = scratch / "package.ll"
    with ir.open("wb") as stream:
        subprocess.run(
            [repo / "medaka_emitter", library / "runtime.mdk", library / "core.mdk", library],
            env=dict(os.environ, MEDAKA_EMIT_HALF="package"), stdout=stream, check=True,
        )
    obj = scratch / "package.o"
    subprocess.run(["clang", "-O2", "-fPIC", "-c", ir, "-o", obj], check=True)
    worker = scratch / "worker"
    wrapper = scratch / "link-cc"
    wrapper.write_text(
        "#!/usr/bin/env python3\nimport os, sys\n"
        "args = sys.argv[1:]\n"
        f"if '-o' in args and args[args.index('-o') + 1] == {str(worker)!r}:\n"
        f"    args.extend([{str(obj)!r}, '-Wl,-u,mdk_pkg'])\n"
        "os.execvp('clang', ['clang', *args])\n"
    )
    wrapper.chmod(0o755)
    subprocess.run(
        [repo / "medaka", "build", "--stamp-build", entry, "-o", worker],
        cwd=repo, env=dict(os.environ, CC=str(wrapper), MEDAKA_CODEGEN_JOBS="1"),
        stdout=sys.stderr, check=True,
    )
    return worker


def measure(worker):
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow(["input", "elapsed_ms", "rss_kib"])
    with subprocess.Popen(
        [worker], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1
    ) as proc:
        for index in range(1, 201):
            start = time.monotonic_ns()
            proc.stdin.write("1\n" if index == 1 else "it + 1\n")
            proc.stdin.flush()
            observed = proc.stdout.readline().strip()
            if observed != f'Ok "{index}"':
                raise ValueError(f"input {index} returned {observed!r}")
            elapsed = (time.monotonic_ns() - start) / 1e6
            status = Path(f"/proc/{proc.pid}/status").read_text().splitlines()
            rss = next(line.split()[1] for line in status if line.startswith("VmRSS:"))
            writer.writerow([index, elapsed, rss])
        proc.stdin.close()
        if proc.wait() != 0:
            raise RuntimeError("worker failed on exit")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="medaka-phrase-measure-") as directory:
        measure(build(args.checkout.resolve(), Path(directory)))
