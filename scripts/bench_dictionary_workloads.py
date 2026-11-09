#!/usr/bin/env python3
"""Measure two existing workloads with one isolated Medaka compiler.

Run once for each arm, with different output directories:
  python3 scripts/bench_dictionary_workloads.py --medaka /path/to/arm/medaka \
      --source-root /path/to/common/source --output /tmp/arm-results \
      --expect-workers some --toolchain-bin /usr/lib/llvm-19/bin
The two compilers (including their sibling emitters) must each be self-built for
that arm, twice after a codegen change, with CC and MEDAKA_LLVM_BINDIR pinned
to the same toolchain supplied here. The common source root pins both inputs;
its compiler and PDS sources and both arms' stdlib must be identical apart from
the experimental compiler pass. Compare result.json and the retained outputs.
Requires valgrind/Callgrind, clang, and enough disk and time for native builds.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import time

SUMMARY = re.compile(r"^summary: (\d+)$", re.MULTILINE)
TOTAL = re.compile(r"^\[perf\] total\s+\S+\s+([0-9.eE+-]+)MB", re.MULTILINE)
MST = re.compile(r"^MSTINSERT 1000 1000 allocBytes=(\d+)$", re.MULTILINE)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(command, env, cwd):
    completed = subprocess.run(command, cwd=cwd, env=env, text=True, capture_output=True)
    if completed.returncode:
        raise RuntimeError(f"{command!r}: exit {completed.returncode}\n"
                           f"stdout:\n{completed.stdout}\nstderr:\n{completed.stderr}")
    return completed


def build(medaka, source, output, env, root):
    print(f"building {source} -> {output}", flush=True)
    start = time.monotonic()
    result = run([str(medaka), "build", "--keep-ir", str(source), "-o", str(output)], env, root)
    elapsed = time.monotonic() - start
    output.with_suffix(".build.log").write_text(result.stdout + result.stderr)
    ir_path = Path(str(output) + ".ll")
    ir = ir_path.read_text()
    workers = re.findall(r"(?m)^define [^\n]*@mdk\.user\.247370656369616c697a6524", ir)
    return {"seconds": elapsed, "binary_bytes": output.stat().st_size,
            "binary_sha256": sha(output), "ir_bytes": ir_path.stat().st_size,
            "ir_sha256": sha(ir_path),
            "specialization_worker_definitions": len(workers)}


def profile(command, name, output, env, root):
    print(f"Callgrind: {name}", flush=True)
    callgrind = output / f"{name}.callgrind"
    result = run(["valgrind", "--tool=callgrind", "--quiet",
                  f"--callgrind-out-file={callgrind}", *command], env, root)
    summary = SUMMARY.search(callgrind.read_text())
    if not summary:
        raise RuntimeError(f"missing Callgrind summary: {callgrind}")
    (output / f"{name}.stdout").write_text(result.stdout)
    (output / f"{name}.stderr").write_text(result.stderr)
    for mode in ("yes", "no"):
        annotated = run(["callgrind_annotate", f"--inclusive={mode}", "--threshold=100", str(callgrind)], env, root)
        (output / f"{name}.{'inclusive' if mode == 'yes' else 'exclusive'}").write_text(annotated.stdout)
    return result, int(summary.group(1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--medaka", type=Path, required=True)
    parser.add_argument("--source-root", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--expect-workers", choices=("none", "some"), required=True)
    parser.add_argument("--toolchain-bin", type=Path, required=True,
                        help="directory containing the pinned clang and LLVM tools")
    args = parser.parse_args()
    if not shutil.which("valgrind") or not shutil.which("callgrind_annotate"):
        parser.error("valgrind and callgrind_annotate are required")
    medaka, root, out = args.medaka.resolve(), args.source_root.resolve(), args.output.resolve()
    out.mkdir(parents=True, exist_ok=False)
    emitter = medaka.parent / "medaka_emitter"
    compiler_sha, emitter_sha = sha(medaka), sha(emitter)
    driver = root / "compiler/entries/profile_modules_main.mdk"
    target = root / "compiler/frontend/lexer.mdk"
    app = root / "pds/test/performance_resource_main.mdk"
    env = {k: v for k, v in os.environ.items() if not k.startswith("MEDAKA_")}
    toolchain = args.toolchain_bin.resolve()
    clang = (toolchain / "clang").resolve(strict=True)
    clang_sha = sha(clang)
    tool_paths = [(toolchain / name).resolve() for name in
                  ("clang", "ld.lld", "llvm-as", "llvm-link", "llvm-lto2", "llvm-split", "opt")
                  if (toolchain / name).is_file()]
    tool_hashes = {str(path): sha(path) for path in tool_paths}
    env.update({"PATH": str(toolchain) + os.pathsep + env["PATH"], "CC": str(clang),
                "MEDAKA_LLVM_BINDIR": str(toolchain),
                "MEDAKA_ROOT": str(medaka.parent), "MEDAKA_EMITTER": str(emitter),
                "MEDAKA_STRICT": "1", "MEDAKA_CACHE_DIR": str(out / "cache"),
                "GC_INITIAL_HEAP_SIZE": "2147483648"})
    version = run([str(medaka), "--version"], env, root).stdout.strip()
    arm_root = medaka.parent
    arm_commit = run(["git", "rev-parse", "HEAD"], env, arm_root).stdout.strip()
    arm_tree = run(["git", "rev-parse", "HEAD^{tree}"], env, arm_root).stdout.strip()
    arm_status = run(["git", "status", "--porcelain"], env, arm_root).stdout
    arm_patch = run(["git", "diff", "--binary", "HEAD"], env, arm_root).stdout
    (out / "compiler-source.patch").write_text(arm_patch)
    (out / "compiler-source.status").write_text(arm_status)
    source_commit = run(["git", "rev-parse", "HEAD"], env, root).stdout.strip()
    source_tree = run(["git", "rev-parse", "HEAD^{tree}"], env, root).stdout.strip()
    source_status = run(["git", "status", "--porcelain"], env, root).stdout
    patch = run(["git", "diff", "--binary", "HEAD"], env, root).stdout
    (out / "source.patch").write_text(patch)
    (out / "source.status").write_text(source_status)
    tools = {"clang": run([str(clang), "--version"], env, root).stdout.splitlines()[0],
             "clang_path": str(clang), "clang_sha256": clang_sha,
             "llvm_bindir": str(toolchain), "tool_sha256": tool_hashes,
             "valgrind": run(["valgrind", "--version"], env, root).stdout.strip(),
             "python": platform.python_version(), "platform": platform.platform()}
    stamps = {}
    for name in (".medaka.srcstamp", ".medaka_emitter.srcstamp"):
        stamp = medaka.parent / name
        if not stamp.is_file():
            raise RuntimeError(f"missing source stamp: {stamp}")
        stamps[name] = stamp.read_text().strip()
    checked = run([str(medaka), "check", "--json", str(target)], env, root)
    diagnostics = json.loads(checked.stdout)["files"]
    if checked.stderr or any(d.get("severity") == 1 for f in diagnostics for d in f["diagnostics"]):
        raise RuntimeError(f"compiler check produced errors: {checked.stdout} {checked.stderr}")
    (out / "check.stdout").write_text(checked.stdout)
    for file in diagnostics:
        prefix = str(root) + os.sep
        if file["file"].startswith(prefix):
            file["file"] = file["file"][len(prefix):]
    normalized_check = json.dumps({"files": diagnostics}, sort_keys=True, separators=(",", ":")) + "\n"
    (out / "check.normalized.json").write_text(normalized_check)
    compiler = out / "profile_modules"
    pds = out / "pds_resource"
    compiler_build = build(medaka, driver, compiler, env, root)
    compiler.with_suffix(".build.log").rename(out / "compiler.cold.log")
    app_build = build(medaka, app, pds, env, root)
    pds.with_suffix(".build.log").rename(out / "pds.cold.log")
    # The initial builds above warm the caches; use subsequent builds to reduce
    # one-sided scheduling noise. Build logs are retained per attempt.
    warm = {}
    for label, source, binary in (("compiler", driver, compiler), ("pds", app, pds)):
        samples = []
        for i in range(3):
            sample = build(medaka, source, binary, env, root)
            binary.with_suffix(".build.log").rename(out / f"{label}.warm-{i + 1}.log")
            samples.append(sample)
        warm[label] = samples
    compiler_build["warm_builds"] = warm["compiler"]
    app_build["warm_builds"] = warm["pds"]
    for binary, build_result in ((compiler, compiler_build), (pds, app_build)):
        measured = build_result["warm_builds"][-1]
        if measured["binary_sha256"] != sha(binary):
            raise RuntimeError(f"measured binary changed: {binary}")
        build_result["measured_executable"] = {
            "path": str(binary), "binary_bytes": binary.stat().st_size,
            "binary_sha256": sha(binary), "ir_sha256": sha(Path(str(binary) + ".ll"))}
    worker_counts = {label: builds[-1]["specialization_worker_definitions"]
                     for label, builds in warm.items()}
    for label, count in worker_counts.items():
        if (args.expect_workers == "none" and count != 0) or (
                args.expect_workers == "some" and count == 0):
            raise RuntimeError(f"expected {args.expect_workers} specialization workers in {label}, found {count}")
    perf_env = {**env, "MEDAKA_PERF": "1"}
    args_compiler = [str(compiler), str(root / "stdlib/runtime.mdk"),
                     str(root / "stdlib/core.mdk"), str(target), str(root / "compiler"),
                     str(root / "stdlib")]
    compiler_run, compiler_ir = profile(args_compiler, "compiler", out, perf_env, root)
    total = TOTAL.search(compiler_run.stderr)
    if not total or not all(f"[perf] {x}\t" in compiler_run.stderr
                            for x in ("parse", "load", "desugar", "resolve", "typecheck")):
        raise RuntimeError(f"compiler profile did not complete: {compiler_run.stderr}")
    app_run, app_ir = profile([str(pds), "mst-insert", "1000"], "pds", out, env, root)
    mst = MST.fullmatch(app_run.stdout.strip())
    if not mst or app_run.stderr:
        raise RuntimeError(f"unexpected PDS output: {app_run.stdout!r} {app_run.stderr!r}")
    if sha(medaka) != compiler_sha or sha(emitter) != emitter_sha:
        raise RuntimeError("compiler or emitter changed during measurement")
    if any(sha(Path(path)) != digest for path, digest in tool_hashes.items()):
        raise RuntimeError("LLVM tool changed during measurement")
    result = {
        "compiler": str(medaka), "version": version,
        "compiler_sha256": compiler_sha, "emitter_sha256": emitter_sha,
        "compiler_source_commit": arm_commit, "compiler_source_tree": arm_tree,
        "compiler_source_status": arm_status,
        "source_root": str(root), "source_commit": source_commit, "source_tree": source_tree,
        "source_status": source_status, "compiler_stamps": stamps, "tools": tools,
        "expected_workers": args.expect_workers, "compiler_driver_sha256": sha(driver),
        "compiler_target_sha256": sha(target), "application_driver_sha256": sha(app),
        "environment": {k: env[k] for k in ("MEDAKA_ROOT", "MEDAKA_EMITTER", "MEDAKA_STRICT", "MEDAKA_LLVM_BINDIR", "CC", "PATH", "GC_INITIAL_HEAP_SIZE")},
        "locale": {k: env.get(k) for k in ("LANG", "LC_ALL", "TZ", "LD_PRELOAD")},
        "compiler_workload": {"entry": str(target), "build": compiler_build,
                              "instructions": compiler_ir,
                              "profile_allocated_mib": float(total.group(1)),
                              "check_stdout_sha256": hashlib.sha256(checked.stdout.encode()).hexdigest(),
                              "check_normalized_sha256": hashlib.sha256(normalized_check.encode()).hexdigest(),
                              "check_normalization": "Remove the exact common source-root prefix from file fields only; preserve all diagnostics and ranges."},
        "pds_mst_insert_1000": {"build": app_build, "instructions": app_ir,
                                "allocated_bytes": int(mst.group(1)), "entries": 1000},
    }
    encoded = json.dumps(result, indent=2) + "\n"
    (out / "result.json").write_text(encoded)
    print(encoded, end="")


if __name__ == "__main__":
    main()
