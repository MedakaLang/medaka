#!/usr/bin/env python3
"""Measure generic and manual String map lookup with a second Int dictionary.

Example: python3 scripts/bench_dictionary_specialize.py --medaka ./medaka --output /tmp/dict-bench
The compiler and its sibling medaka_emitter must be fresh. Run once per compiler
and compare result.json; the two calls need separate output directories.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = ROOT / "test/bench_fixtures/dictionary_specialize.mdk"
ITERATIONS = 100_000
MODES = ("generic-get", "manual-get", "generic-has", "manual-has", "int-get")
EXPECTED = {
    "generic-get": 48_420_000,
    "manual-get": 48_420_000,
    "generic-has": 80_000,
    "manual-has": 80_000,
    "int-get": 69_740_308,
}
RESULT = re.compile(r"result=(-?\d+) seconds=([0-9.eE+-]+) bytes=([0-9.eE+-]+)")
SUMMARY = re.compile(r"^summary: (\d+)$", re.MULTILINE)


def run(command, env):
    result = subprocess.run(command, env=env, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(
            f"command failed ({result.returncode}): {command!r}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def measure(executable, out, env, mode, iterations):
    callgrind = out / f"callgrind-{mode}-{iterations}.out"
    result = run([
        "valgrind", "--tool=callgrind", "--quiet",
        f"--callgrind-out-file={callgrind}",
        str(executable), mode, str(iterations), "18", "1502", "missing",
    ], env)
    values = RESULT.search(result.stdout)
    summary = SUMMARY.search(callgrind.read_text())
    if not values or not summary:
        raise RuntimeError(f"invalid benchmark output for {mode}: {result.stdout!r}")
    allocation = float(values.group(3))
    if allocation < 0:
        raise RuntimeError(f"negative allocation for {mode}: {allocation}")
    return {
        "instructions": int(summary.group(1)),
        "checksum": int(values.group(1)),
        "allocated_bytes": allocation,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--medaka", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if shutil.which("valgrind") is None:
        parser.error("Valgrind with Callgrind is required for this benchmark")
    medaka = args.medaka.resolve()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    executable = out / "dictionary_specialize"
    env = {key: value for key, value in os.environ.items() if not key.startswith("MEDAKA_")}
    env.update({
        "MEDAKA_ROOT": str(medaka.parent),
        "MEDAKA_STRICT": "1",
        "MEDAKA_EMITTER": str(medaka.parent / "medaka_emitter"),
        "GC_INITIAL_HEAP_SIZE": "2147483648",
    })
    version = run([str(medaka), "--version"], env).stdout.strip()
    started = time.monotonic()
    build = run([str(medaka), "build", "--keep-ir", str(FIXTURE), "-o", str(executable)], env)
    build_seconds = time.monotonic() - started
    (out / "build.log").write_text(build.stdout + build.stderr)
    results = {}
    for mode in MODES:
        setup = measure(executable, out, env, mode, 0)
        sample = measure(executable, out, env, mode, ITERATIONS)
        if sample["checksum"] != EXPECTED[mode] or setup["checksum"] != 0:
            raise RuntimeError(f"wrong result for {mode}: setup={setup}, sample={sample}")
        delta = sample["instructions"] - setup["instructions"]
        if delta <= 0:
            raise RuntimeError(f"nonpositive instruction delta for {mode}: {delta}")
        results[mode] = {"setup": setup, "sample": sample, "instruction_delta": delta}
    report = {
        "compiler": str(medaka),
        "compiler_version": version,
        "compiler_sha256": sha256(medaka),
        "emitter_sha256": sha256(medaka.parent / "medaka_emitter"),
        "fixture_sha256": sha256(FIXTURE),
        "iterations": ITERATIONS,
        "build_seconds": build_seconds,
        "binary_bytes": executable.stat().st_size,
        "ir_bytes": Path(str(executable) + ".ll").stat().st_size,
        "modes": results,
    }
    encoded = json.dumps(report, indent=2) + "\n"
    (out / "result.json").write_text(encoded)
    print(encoded, end="")


if __name__ == "__main__":
    main()
