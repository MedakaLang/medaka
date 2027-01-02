#!/bin/sh
# BUILD THE NATIVE `medaka` CLI.  Two modes, auto-selected:
#
#   WARM (./medaka_emitter present — the day-to-day loop): a 2-stage rebuild from
#   CURRENT source with NO seed and NO C3a gate.
#     stage A: the existing emitter compiles compiler/entries/llvm_emit_modules_main.mdk
#              -> a FRESH ./medaka_emitter (re-emits its own graph; clang).
#     stage B: the fresh emitter compiles compiler/driver/medaka_cli.mdk -> ./medaka.
#   Always-2-stage is correct; the rebuilt emitter's self-consistency is guaranteed
#   separately by test/selfcompile_fixpoint.sh (not run here), so the warm loop is
#   sound.  A CONTENT-FINGERPRINT short-circuit skips stage A when everything that
#   can change the emitter binary — its own import closure, stdlib/**.mdk, and
#   runtime/*.c (it links medaka_rt.c; e.g. floatToString feeds float-literal
#   codegen, issue #182) — hashes to what ./medaka_emitter was built from (can be
#   disabled with FORCE_EMITTER_REBUILD=1).  See "Emitter provenance" below for
#   why this is a hash and NOT a timestamp, and FP_FULL there for the file set.
#
#   COLD (no ./medaka_emitter — fresh clone): bootstrap emitter_v0 from the gzipped
#   committed seed (test/bootstrap_from_seed.sh, TOLERANT — a lagging seed only WARNS,
#   never aborts). It is this tree's emitter as the seed compiled it, so it compiles
#   ./medaka, and stage A is not taken (see THE SEED'S EMITTER).
#
#   Either mode can be short-circuited further by the BUILD CACHE (see that section):
#   a binary some other worktree already built from this exact source is copied into
#   place instead of being rebuilt. It is an accelerator only — any miss, absent cache
#   directory, or failed entry validation falls back to the build described above.
#
# Either way the result is a self-contained native `medaka` binary doing
# check/fmt/new/build/run/test/repl/lsp.  `medaka build` shells out to the emitter,
# which it finds beside itself (`<exeDir>/medaka_emitter`); a binary written anywhere
# else needs MEDAKA_EMITTER, which the hint printed at the end gives.
#
# OPT-IN like the other LLVM scripts: skips cleanly (exit 2) when clang or libgc
# is absent.
#
# Usage:  sh test/build_native_medaka.sh [output-path]   (default ./medaka)
#         MEDAKA_LINK_ENTRY=compiler/entries/<x>.mdk sh test/build_native_medaka.sh <output-path>
#         MEDAKA_MODULE_STORE= sh test/build_native_medaka.sh   (no module store; see builder_emit)
#           Stage A, then that entry in place of the CLI: the same emitter and the
#           same partitioned link, with no package, provenance object or cache.
# Exit:   0 on success; 2 if clang/libgc absent (opt-in skip); 1 on any failure.
set -u
# A build that starts again with two stages (see THE CODE GENERATOR IN ONE STAGE)
# hands its first second and what it had to say to the script it becomes.
BUILD_T0="${MEDAKA_BUILD_STARTED:-$(date +%s)}"
BUILD_SAID="${MEDAKA_BUILD_SAID:-}"
BUILD_AGAIN=0
[ -z "$BUILD_SAID" ] || BUILD_AGAIN=1
unset MEDAKA_BUILD_STARTED MEDAKA_BUILD_SAID
# The binaries built here are shared by the fingerprint of their source (BUILD
# CACHE), which a switch that changes their code alone is not part of: the
# functions a caller's build makes region sites are not this build's.
unset MEDAKA_REGION_FUNCTIONS

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# pcg_partition() lives in test/lib/pcg_partition.sh so
# test/diff_compiler_partition_stability.sh can source the exact code this
# script runs, without running a build (#2780).
. "$ROOT/test/lib/pcg_partition.sh"
# FP_ENTRY, FP_ROOTS, HASH_KIND, hash_stream, fp_full_file_list, src_fingerprint_full.
. "$ROOT/test/lib/emitter_fingerprint.sh"
. "$ROOT/test/lib/builder_share.sh"
. "$ROOT/test/lib/interface_stamp.sh"
CC="${CC:-clang}"
STACK_SIZE="${STACK_SIZE:-0x20000000}"

# Boehm collects when allocation since the last GC reaches ~heap size; the emitter
# churns ~15 GB of transient garbage over a ~100 MB live set, so a small initial
# heap forces far more collections during self-compile emit than a large one
# does. A large initial heap defers most of that GC work. These emitter runs are
# SERIAL (stage A then B), so the extra RSS (~1 GB) doesn't contend. Measured on
# this box (Debian 13, 12-core/32GB) on 2026-09-05, `make medaka` on a forced
# cache-miss full rebuild (FORCE_EMITTER_REBUILD=1, MEDAKA_BUILD_CACHE_DIR=):
# GC_INITIAL_HEAP_SIZE unset (Boehm default) 288.4s → 1 GiB (this default) 268.3s
# — about 7% faster, ~20s saved, at current codebase scale. The 1 GiB arm re-ran at
# 272.0s later the same day, so treat ~4s as this box's run-to-run noise floor and
# read the ~20s delta as signal only because it clears it. Re-derive with
# `time sh test/build_native_medaka.sh` under each setting rather than trusting
# this figure indefinitely.
# (Not applied to the parallel oracle build, where 10× the RSS causes memory
# pressure that erases the win — see test/build_oracles.sh.) User env value wins.
# The stdlib package emit runs at the same size: 7 to 8 CPU-seconds and 1.3 GB at
# 1 GiB, no faster at 2 or 3 GiB (archive/perf/2026-12-23-package-emit.hNhXkT/REPORT.md).
export GC_INITIAL_HEAP_SIZE="${GC_INITIAL_HEAP_SIZE:-1073741824}"
OUT="${1:-$ROOT/medaka}"
EMITTER="$ROOT/medaka_emitter"
RT="$ROOT/runtime/medaka_rt.c"
PROCESS_RT="$ROOT/runtime/medaka_process.c"
STDIO_RT="$ROOT/runtime/medaka_stdio.c"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
DRIVER="$ROOT/compiler/entries/llvm_emit_modules_main.mdk"
CLI="$ROOT/compiler/driver/medaka_cli.mdk"
SELFHOST="$ROOT/compiler"
STDLIB="$ROOT/stdlib"
FORCE_EMITTER_REBUILD="${FORCE_EMITTER_REBUILD:-0}"
# OPT-IN, DEFAULT OFF (issue #1928 follow-up). When 1, stage B skips the clang link
# of ./medaka if a `.medaka.srcstamp` beside it says it was already built from
# exactly this compiler source. Unset/0 keeps the historical behaviour — stage B
# ALWAYS relinks — which is what the hot local dev loop and every other CI job get.
# Only CI's `inlang` job sets this: it downloads ./medaka from the `build` job and
# then runs `make test`, whose `.PHONY` `medaka` prerequisite would otherwise
# re-link (~55 s) over the binary it just downloaded. See stage B below.
SKIP_CLI_LINK_IF_FRESH="${SKIP_CLI_LINK_IF_FRESH:-0}"

# ---- ONE STAGE: the developer's loop ---------------------------------------------
# `medaka` runs as the emitter when started as `medaka_emitter` or under
# MEDAKA_EMITTER_MODE=1, so a tree needs one binary, and the binary that compiles a
# tree need not be built from it: an earlier `medaka` will do, as stage A's emitter
# always was one. A default build keeps such a binary, the BUILDER, under
# .medaka/builder/, has it compile the CLI graph, installs the result as ./medaka and
# hard-links that as ./medaka_emitter. Stage A is not taken.
#
# What differs from two stages is the machine code of ./medaka: it is the work of the
# builder's code generator, where two stages give the tree's own. So two stages are
# taken whenever that is asked for, is found to matter, or one cannot be:
#   MEDAKA_TWO_STAGE=1, or CI set (the fixpoint, the seed and a release are two-stage);
#   FORCE_EMITTER_REBUILD=1, an explicit output path, MEDAKA_LINK_ENTRY;
#   the builder's code generator (compiler/backend, compiler/ir, runtime/) is not
#     this tree's and the two print different IR for the stdlib package (see THE
#     CODE GENERATOR IN ONE STAGE);
#   no builder is kept and none is taken (see A BUILDER FOR A TREE THAT HAS NONE),
#     or it crashed, or its IR does not fit the runtime's ABI.
# A two-stage build leaves its ./medaka as the builder of the builds after it, so the
# builder changes only then. That is deliberate: what the builder keeps between runs
# is keyed on its identity.
#
# A tree the builder REJECTS (exit 1 or 3: a parse error, a diagnostic) fails the
# build with its diagnostics, at once: no second emitter, no seed bootstrap. A tree
# whose own compiler would accept what the builder rejects needs MEDAKA_TWO_STAGE=1
# once, which also makes the result the builder.
MEDAKA_TWO_STAGE="${MEDAKA_TWO_STAGE:-}"
[ -z "$MEDAKA_TWO_STAGE" ] && [ -n "${CI:-}" ] && MEDAKA_TWO_STAGE=1
BUILDER_DIR="$ROOT/.medaka/builder"
BUILDER="$BUILDER_DIR/medaka_emitter"
# Where the record a tree was handed is kept (see THE RECORD THAT GOES WITH A BINARY),
# and where its emissions look for one: MEDAKA_UNIT_BASE, when set, names another
# directory, and empty names none.
BASE_RECORD_DIR="$ROOT/.medaka/base-record"
UNIT_BASE="${MEDAKA_UNIT_BASE-$BASE_RECORD_DIR}"
BUILDER_STAMP="$BUILDER_DIR/codegen.srcstamp"
BUILDER_BACKEND_STAMP="$BUILDER_DIR/backend.srcstamp"
# `main` and the builder's digest when the builder is of sources the merge queue tested
# (builder_sources_on_main held in the build that kept it, or the box's cache gave
# it); absent otherwise. Read by builder_kin in other trees (test/lib/builder_share.sh).
BUILDER_SOURCES_STAMP="$BUILDER_DIR/sources"
# Present while the builder is one the box stored for another code generator
# (builder_take_last) and no build by it has stood in this tree. Until one has,
# what it refuses or cannot link is taken as its being the wrong builder for the
# tree, and the build goes on with two stages, as it would have with no builder.
BUILDER_UNTRIED="$BUILDER_DIR/untried"
# THE BUILDER'S GENERATION. A one-stage build is as fast as its builder is: the unit
# store's keys, the program record and the front end's stores are the builder's, not
# this tree's. A change that makes a compiler build faster therefore reaches a tree
# only when its builder is replaced, which nothing does but a two-stage build, and a
# tree whose builder prints this tree's IR never takes one. Such a change raises
# BUILDER_GENERATION. A kept builder of an earlier generation is replaced by the next
# build that may leave one (a later one stays: a tree switched back to an older
# branch builds with it as well): the tree takes the box's builder of this generation
# (BUILDER_KEY), or goes two stages, of which the old builder still does the first
# (see STAGE A BY THE BUILDER). One build pays for it; the builder's stores are
# keyed on its identity, so the new one's start empty.
#
# A raise is not free: every tree on the box takes two stages once for it, 70 to 125 s
# each where one stage takes 15 to 30
# (archive/perf/2026-12-25-record-for-fresh-trees.BNyeKX/REPORT.md). A change that
# only a tree with no builder of its own gains from does not need one: such a tree
# takes the box's builder, and main moves the code generator's sources, and with them
# BUILDER_KEY, about once an hour.
BUILDER_GENERATION=7
BUILDER_GENERATION_STAMP="$BUILDER_DIR/generation"
# The stdlib package object of the last build and the key it was emitted under: a
# one-stage link needs a package before the binary that emits this tree's exists.
PKG_KEEP_DIR="$ROOT/.medaka/package"
# The digest of the runtime/ the kept package's emitter was linked with (see THE
# CODE GENERATOR IN ONE STAGE).
PKG_KEEP_RUNTIME="$PKG_KEEP_DIR/runtime"

# Never link an older emitter's closure layout against the current runtime.
ABI_VERSION="$(awk '
  /^[[:space:]]*#[[:space:]]*define[[:space:]]+MDK_ABI_VERSION([[:space:]]|$)/ {
    count++
    if ($0 ~ /^#define MDK_ABI_VERSION [0-9]+$/) version = $3
    else invalid = 1
  }
  END { if (count == 1 && !invalid) print version }
' "$ROOT/runtime/medaka_abi.h")"
case "$ABI_VERSION" in ''|*[!0-9]*) echo "FAIL: invalid runtime ABI version"; exit 1 ;; esac

# A kept package of another runtime ABI links with nothing this tree builds. It goes
# before a builder is looked for, and the kept builder with it: a builder that is
# taken brings its own package, and a tree that keeps one takes none.
drop_foreign_package() {
  _dp_abi="$(grep -aoE 'mdk_runtime_abi_[0-9]+' "$PKG_KEEP_DIR/package.o" 2>/dev/null | sort -u)"
  [ -n "$_dp_abi" ] && [ "$_dp_abi" != "mdk_runtime_abi_$ABI_VERSION" ] || return 0
  echo "package: the kept stdlib package is of another runtime ABI than this tree's ($ABI_VERSION), so it is not used."
  rm -f "$PKG_KEEP_DIR/package.o" "$PKG_KEEP_DIR/key" "$PKG_KEEP_RUNTIME" "$BUILDER"
}
drop_foreign_package

# ---- PARALLEL CODEGEN: ThinLTO on BOTH links (issues #2681, #2725) --------------
# ON BY DEFAULT where the LLVM tools it needs are actually present, and used for
# BOTH links this script performs: stage A's emitter and stage B's ./medaka CLI.
#
# Handing clang one ~17 MB (emitter) or ~35 MB (CLI) IR module gets one
# single-threaded -O2 pipeline out of a 12-core box. When lld is discoverable,
# pcg_link instead cuts that module into ONE PARTITION PER SOURCE MODULE
# (pcg_partition, from the emitter's own `; mdk-module` markers), compiles each to
# ThinLTO bitcode CONCURRENTLY (`clang -x ir -O2 -flto=thin -c`, $MEDAKA_CODEGEN_JOBS
# at a time), and hands the results to a single ThinLTO link whose backend is itself
# parallel (`-flto=thin -fuse-ld=lld -Wl,--thinlto-jobs=N`). ThinLTO's per-module
# summaries carry inlining ACROSS partition boundaries, which is the thing a
# partition-local `opt`/`llc` scheme gives up. Set MEDAKA_PARALLEL_CODEGEN=0 to force
# the single `clang -O2` link on both stages; that is also what runs, silently but
# positively logged, wherever lld is absent (CI runner layouts vary — see
# pcg_discover, and MEDAKA_LLVM_BINDIR there for a toolchain it would not find).
#
# Partitioning by MODULE rather than by round-robin function (issue #2727) makes a
# partition's bytes depend only on the modules in it, so lld's --thinlto-cache-dir
# serves every partition an edit did not touch. Measured on the stage-B IR, one
# partition of 77 moved by each: a one-line edit to compiler/tools/lint.mdk, and a
# one-line edit to compiler/frontend/desugar.mdk. Round-robin gave every partition a
# share of every edit, and its module identifiers additionally carried the per-build
# `mktemp` path, which put a fresh key on every entry (issue #2752, fixed by the `cd`).
#
# Two things still cost more than one partition, both by construction rather than by
# accident. @mdk_program_main is the concatenation of every module's initializers and
# lives in the `program` partition, so adding or removing a TOP-LEVEL binding moves
# that partition as well as the module's own. And an edit inside the EMITTER's import
# closure rebuilds the emitter in stage A, after which a different emitter emits
# stage B — every module whose IR that changes is a real change, not a partitioning
# artifact. Measured, both stages, warm cache: a lint.mdk edit wrote 7 of 117 cache
# entries with stage A skipped; renaming a generated binder in desugar.mdk, which
# touches every desugared `do` block in the tree, wrote 18.
#
# 🚨 GRANULARITY IS THE WHOLE MECHANISM, not a tuning parameter. lld keys the cache
# on a module's import closure as well as on its own bytes, so a partition is
# skippable only if it does not import the one that changed. Coalescing the CLI's
# 411 scopes into 8 fat partitions makes every partition an importer of every other,
# and the cache then serves NOTHING after an edit. Measured on the real CLI IR with
# the partition objects held fixed and only the link timed:
#            cold   relink, same objects   relink after a 2-line lint.mdk edit
#   8 parts   24s   0s  (10/10 reused)     23s   (8 entries written, 1 reused)
#   73 parts  32s   1s  (74/74 reused)     6s    (5 entries written, 68 reused)
# The 5 written at module granularity are the edited partition plus its four real
# importers — the cost the mechanism is supposed to have. That is why the partition
# count is DERIVED from the module set and not set to a machine-sized number, and
# why $MEDAKA_CODEGEN_JOBS is a separate knob: the two used to be one variable, and
# tying the partition count to the core count is what made the cache useless.
#
# WHAT A PARTITION IMPORTS IS KEPT SMALL BY THE PARTITIONER, because the import
# limit above covers functions only. A link imports the definition of every global
# variable a function refers to, and every `alwaysinline` function a partition
# calls. One constant of the `program` scope read by 558 of 872 partitions keyed
# each of them by `program`, which changes with nearly every edit: one merge from a
# saved cache, CI hit 789 of 871 partition objects and still linked for 35 s.
# pcg_partition defines a global behind an alias and gives the always-inline
# functions of `program` a partition of their own, and that link takes 11 s; with
# the inliner numbering its inlinings within a function, 864 hits and 3 s
# (archive/perf/2026-12-25-ci-codegen-cache.vtgl4w6k/REPORT.md).
# test/diff_compiler_partition_edits.sh asks lld what the fixture's link imports.
#
# 🚨 NOTHING PER-BUILD MAY ENTER THE LTO UNIT, or the cache above is worthless.
# Every partition imports from runtime/medaka_rt.c, so anything that changes that
# file's summary hash changes every partition's cache key. The three build-provenance
# stamps are the standing instance: they change on every compiler edit, so they live
# in a generated provenance.c compiled WITHOUT -flto (see stage B) and
# medaka_rt.c stays byte-identical across builds. Measured on identical partitions
# and one edit, varying only the fingerprint: unchanged — 4s, 5 entries written, 68
# reused; changed — 23s, 73 written, 0 reused. Moving medaka_rt.c itself out of the
# LTO unit fixes the cache the same way and costs ~7.7% of interpreter runtime over
# 3 interleaved reps — the trade the naive-split arm below already lost.
#
# ONE BUILD PER WORKTREE IS UN-PARTITIONED BY CONSTRUCTION, and that is not a bug to
# fix. Stage A always runs the PREVIOUS generation's emitter, so in a worktree whose
# ./medaka_emitter was built before the `; mdk-module` markers existed, stage A's IR
# has none. pcg_partition degrades that to a single ThinLTO module, labelled
# thinlto-nomark-1 in the log and in the build-cache key (it is a different binary
# from a partitioned one and must not be served as one). The emitter stage A builds
# from that IR does emit markers, so stage B and every build after it partition
# normally. A marker that is present but unreadable is still a hard failure.
#
# Measured on this box (Debian 13, 12-core/32GB) on 2026-09-08, on the real emitted
# CLI IR (34.6 MB):
#   * FULL-MISS BUILD is unmoved by granularity: stage-B link 43.5s at 8 partitions
#     vs 42.5s at 73, 2 reps each interleaved on a fresh $MEDAKA_SCRATCH.
#   * A warm stage-B link is mostly NOT the link: partitioning and the partition
#     compiles are redone every build and only the ThinLTO backend is cached, so
#     the floor for an unchanged rebuild is the partition + compile cost, not 0.
#   * INTERPRETER RUNTIME — what every `medaka check`/`test`/`run`, i.e. every gate
#     and oracle in the tree, pays on every invocation, far more often than the CLI
#     is relinked: `check compiler/backend/llvm_emit.mdk`, 3 reps interleaved —
#     plain 15.3s mean, ThinLTO 13.9s, naive split 16.3s. ThinLTO was not slower
#     than plain in any single rep. Granularity does not cost it either: 73
#     partitions measured 14.82s against 15.68s at 8, faster in all three reps,
#     because ThinLTO importing follows the combined summary index and not
#     partition membership.
# The CLI link previously stayed on the plain path because a naive-split CLI
# measured ~5.5% slower at interpreter runtime. That regression is a property of
# NAIVE SPLITTING, not of parallel codegen: it reproduces above as the 16.3s arm,
# and ThinLTO — which keeps cross-partition inlining — does not pay it. So both
# stages take this path now, and $PCG_MODE below describes both.
MEDAKA_PARALLEL_CODEGEN="${MEDAKA_PARALLEL_CODEGEN:-1}"
# HOW MANY partitions. Empty (the default) means DERIVED: one partition per module
# scope in the IR, with each `impl:` group folded onto the module scope before it
# and `program` alone at the end — 73 on the CLI IR, 42 on the emitter's. It is
# derived rather than fixed because the useful number is a property of the source,
# not of the box: what a partition is FOR is to be the unit the ThinLTO cache can
# skip, and a partition holding several modules is skippable only when none of them
# changed. Set it to an integer to coalesce to exactly that many instead, which is
# what the override is for and what a bisect wants.
#
# 🚨 A SMALL value is not a cheaper version of this — it is a different mechanism.
# Coalescing the CLI's 411 scopes into 8 partitions makes every partition an
# importer of every other, so a two-line edit to one module wrote 8 fresh ThinLTO
# cache entries and reused ONE, at 23s of link. The derived count reused 68 of 73,
# at 6s. Full-miss link time and interpreter runtime were both unmoved by the
# difference (measurements under "PARALLEL CODEGEN" above).
MEDAKA_CODEGEN_PARTS="${MEDAKA_CODEGEN_PARTS:-}"
# 0 is not a spelling of "auto": empty already means that, so a 0 is a typo or a
# shell variable that did not expand, and it used to reach awk as a partition count
# of zero and die there in awk's own words. Rejected here, before anything is built.
case "${MEDAKA_CODEGEN_PARTS:-auto}" in
  auto) ;;
  0|*[!0-9]*)
    echo "MEDAKA_CODEGEN_PARTS must be empty (one partition per module scope) or an integer >= 1; got '$MEDAKA_CODEGEN_PARTS'." >&2
    exit 1 ;;
esac

# HOW MANY concurrent jobs, which is a property of the box and NOT of the source:
# it bounds both the partition-compile fan-out and --thinlto-jobs, two concurrency
# levels that never overlap in time (the compiles finish before the link starts,
# and both links are serial points in this script). 8 on this 12-core box is the
# value the ThinLTO path was measured at; leaving ~4 cores idle keeps a concurrent
# build, or the emitter's own GC threads, from contending. It is NOT derived from
# nproc: that would silently re-tune every measurement in this file to whatever
# machine reran it. Setting it to 1 is not the same as MEDAKA_PARALLEL_CODEGEN=0 —
# the module is still partitioned and still linked through ThinLTO, just serially.
MEDAKA_CODEGEN_JOBS="${MEDAKA_CODEGEN_JOBS:-8}"
# How many processes lower units at once in a unit build (see UNITS). The emitter
# forks them after its front end, so each costs the pages it writes, not a front
# end of its own. Four is where the gain flattens: a unit waits for the units it
# imports. The default is two, for memory: with every unit to lower, four processes
# peaked at 10.1 GB together and two at 5.8 GB, for 184 s against 200 s
# (2026-12-23, archive/perf/2026-12-24-units-by-default.sjsdVF), and a build that
# lowers every unit is the rare one.
if [ -z "${MEDAKA_UNIT_JOBS:-}" ]; then
  MEDAKA_UNIT_JOBS=2
  [ "$MEDAKA_CODEGEN_JOBS" = 1 ] && MEDAKA_UNIT_JOBS=1
fi

# lld is the ONLY external tool this path needs, and it is where the parallel
# ThinLTO backend and --thinlto-jobs come from, so every non-Darwin candidate
# directory must hold it. macOS is the exception: ld64.lld does not reliably link
# system frameworks, and Apple's own `ld` supports `-flto=thin` directly, so there
# the link goes through the system linker (see PCG_LTO_LDFLAGS) and NO tool
# directory is required at all. Untested on macOS — no Darwin box was available
# when this was written.
#
# The partitioning needs no tool at all: pcg_partition below cuts the module by its
# own `; mdk-module` markers, in awk.
PCG_NEED_LLD=1
[ "$(uname -s)" = "Darwin" ] && PCG_NEED_LLD=0

# Whether directory $1 supplies what the ThinLTO path needs there: ld.lld off
# Darwin, nothing but its own existence on it. The existence test is not
# ceremony — it is what keeps MEDAKA_LLVM_BINDIR pointed at a toolless directory
# a working way to exercise the plain-clang fallback on BOTH platforms.
pcg_has_tools() {
  [ -d "$1" ] || return 1
  [ "$PCG_NEED_LLD" = "0" ] && return 0
  [ -x "$1/ld.lld" ]
}

# Where ld.lld lives. $MEDAKA_LLVM_BINDIR, if set, is searched INSTEAD of
# everything else — an operator knob for a toolchain in a nonstandard place, and
# the seam that lets the fallback path be exercised rather than asserted (point it
# at a directory without the tools). Otherwise: PATH first; then the versioned
# Debian/Ubuntu directories, which put ld.lld OFF PATH (on this box only
# /usr/bin/clang is on it); then the two Homebrew prefixes, for [B-DUAL-PLATFORM].
# Highest version wins among the /usr/lib/llvm-* candidates. Prints the directory
# to use, or returns nonzero when none supplies it — a runner without lld must
# degrade to the plain clang path, never fail, so no layout is hardcoded as the
# only place to look.
#
# The printed value is used as a directory PREFIX for `-fuse-ld`, so it must be the
# directory that actually holds ld.lld. Off Darwin there is no such directory to
# name: the value is a label for the log line, and PCG_LTO_LDFLAGS never reads it.
pcg_discover() {
  if [ -n "${MEDAKA_LLVM_BINDIR:-}" ]; then
    if pcg_has_tools "$MEDAKA_LLVM_BINDIR"; then
      printf '%s' "$MEDAKA_LLVM_BINDIR"
      return 0
    fi
    return 1
  fi
  if [ "$PCG_NEED_LLD" = "0" ]; then
    printf 'system-ld'
    return 0
  fi
  for _d in "" $(ls -d /usr/lib/llvm-*/bin 2>/dev/null | sort -r) \
            /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin; do
    if [ -z "$_d" ]; then
      if command -v ld.lld >/dev/null 2>&1; then
        _pd="$(dirname "$(command -v ld.lld)")"
        if pcg_has_tools "$_pd"; then
          printf '%s' "$_pd"
          return 0
        fi
      fi
    elif pcg_has_tools "$_d"; then
      printf '%s' "$_d"
      return 0
    fi
  done
  return 1
}

PCG_BIN=""
if [ "$MEDAKA_PARALLEL_CODEGEN" = "1" ]; then
  PCG_BIN="$(pcg_discover || true)"
fi
# The one value every later reader asks for: which codegen path this build's links
# take. Folded into BOTH build-cache keys below, because two binaries built from
# identical source down the two paths are NOT the same bytes — and a key that did
# not carry it would serve one path's binary under the other's name, making any
# later before/after measurement a comparison of one binary with itself.
#
# The `mod` names the PARTITIONING SCHEME, not just the tool. It is there because
# the round-robin scheme this replaced also spelled itself `thinlto-<N>`, so a
# binary one scheme cached would be served under the other's key and launder
# exactly the before/after measurement this field exists to protect. A future
# scheme gets its own word here, in the same commit that introduces it.
#
# The partition COUNT is derived per input, so it is not known here and the label
# says `auto` rather than a number; the per-stage log lines carry the real count.
# The job count is deliberately absent: it changes how long the link takes, never
# what it produces, so folding it in would split the cache for no gain.
PCG_PARTS_USED=""
PCG_MODE_USED=""
#
# CROSS-PARTITION IMPORTING. lld's ThinLTO imports a function into every partition
# that might inline it, and a partition's cache entry is keyed on the content of each
# module it imports from, so one edited module re-runs the back end for every
# partition that imports anything from it. `hot` (the default) sets the import limit
# to zero and compiles the C runtime with MDK_LTO_IMPORT_HOT, which marks the few
# runtime functions generated code calls most `always_inline`; those are imported
# whatever the limit. A partition then depends on its own text and the runtime's.
# The runtime's own, that is: the part of it that holds those functions. rt_objects
# compiles runtime/medaka_rt.c as two modules, the functions marked and everything
# else, so an edit to the rest of the runtime leaves every partition's entry valid.
# `MEDAKA_LTO_IMPORT=full` restores lld's default limit. The policy is part of
# $PCG_MODE, so each has its own cached binaries. Apple's `ld` is left on its
# default: the flag's spelling there is untested.
PCG_IMPORT="${MEDAKA_LTO_IMPORT:-hot}"
case "$PCG_IMPORT" in
  hot|full) ;;
  *) echo "MEDAKA_LTO_IMPORT must be hot or full" >&2; exit 1 ;;
esac
[ "$(uname -s)" = Darwin ] && PCG_IMPORT=full
if [ -n "$PCG_BIN" ]; then
  PCG_MODE="thinlto-mod-${MEDAKA_CODEGEN_PARTS:-auto}"
  [ "$PCG_IMPORT" = hot ] && PCG_MODE="$PCG_MODE-hot"
else
  PCG_MODE="plain"
fi
# What the build ACTUALLY used. pcg_link overwrites it per input; on the plain path,
# and before any link has run, it is just $PCG_MODE.
PCG_MODE_USED="$PCG_MODE"

command -v "$CC" >/dev/null 2>&1 || { echo "no C compiler ($CC) on PATH — skipping (opt-in)"; exit 2; }

# Best-effort sweep of orphaned per-PID staging files (issue #1141): each of
# $EMITTER/$OUT/$SRC_STAMP is built under a PID-suffixed name beside the final path
# and promoted with an atomic `mv`, so a build killed mid-compile (SIGTERM/SIGKILL —
# neither trappable the way EXIT is) can leave a `*.new.<pid>` behind. These never
# collide with a live build (the PID makes each name unique) and are NOT a lock —
# there is nothing here for a killed agent to get permanently stuck behind — so this
# is pure hygiene, not correctness; failures are silently ignored (`|| true`).
find "$ROOT" -maxdepth 1 \( -name 'medaka.new.*' -o -name 'medaka_emitter.new.*' -o -name '.medaka_emitter.srcstamp.new.*' -o -name '.medaka.srcstamp.new.*' \) -mtime +1 -delete 2>/dev/null || true

# ── Emitter provenance: hash the SOURCE, never trust the MTIME ────────────────
#
# An emitter binary's provenance — WHICH SOURCE was it built from — cannot be read
# off its mtime, and this bit every agent on every fresh worktree until 2026-07-13.
#
# The documented warm path is:  cp <other-tree>/medaka_emitter . && make medaka
# `cp` stamps the copy with the CURRENT time, which is NEWER than every file that
# `git worktree add` just checked out. So the old `find -newer "$EMITTER"` test found
# nothing newer and concluded "emitter up-to-date — skipping rebuild" about a binary
# that was, in SOURCE terms, arbitrarily old. It then handed that stale binary to
# stage B, where it died on syntax it predated ("parse error"), and the build fell
# back to a full COLD re-bootstrap from the seed — which additionally printed
#   "C3a WARN: committed seed differs ... (lagging seed)"
# an alarming, entirely unrelated message that sent agents hunting a seed bug that
# was not there. (Concretely: an emitter predating b2990236 cannot parse
# compiler/tools/snapshot.mdk, which now uses `import ... as ...`.)
#
# The mtime is not a weak signal here, it is an ACTIVELY INVERTED one: the staler the
# emitter's origin, the fresher its copy time. So fingerprint the source it was built
# from and keep that beside the binary. A copied-in emitter carries no stamp (the
# stamp is gitignored and never travels with a `cp`), so it is correctly treated as
# unknown-provenance and rebuilt — which is exactly the cheap stage-A emit that makes
# the warm path warm.
SRC_STAMP="$ROOT/.medaka_emitter.srcstamp"

# The same idea, one stage down: WHICH SOURCE was ./medaka (the CLI) linked from.
# Same reasoning as above — the mtime of a downloaded/copied-in ./medaka is an
# inverted signal — so keep the COMPILER-source fingerprint beside it. This stamp
# records FP_COMPILER, not FP_FULL, because that is exactly what stage B stamps into
# the binary through its provenance object and what `liveSourceFingerprint` recomputes at
# runtime ([B-STALENESS]); comparing anything else would compare the wrong thing.
#
# ⚠️ It describes the DEFAULT output path only. This script also gets called with an
# explicit output path (test/refresh_seed.sh links into a `mktemp` file), and a build
# that never wrote $ROOT/medaka must not leave a stamp vouching for it — that would be
# a stale-binary skip, precisely the silent wrongness the stamp exists to prevent. So
# both the read and the write below are gated on $OUT being the default path.
CLI_STAMP="$ROOT/.medaka.srcstamp"
CLI_RUNTIME_STAMP="$ROOT/.medaka/cli-runtime.srcstamp"
EMITTER_TOOLCHAIN_STAMP="$ROOT/.medaka/emitter-toolchain.srcstamp"
CLI_TOOLCHAIN_STAMP="$ROOT/.medaka/cli-toolchain.srcstamp"
CLI_STAMP_APPLIES=0
[ "$OUT" = "$ROOT/medaka" ] && CLI_STAMP_APPLIES=1

# Source stamps also serve consumers that need only the source digest. Keep the
# compiler/linker identity separately so changing LLVM cannot reuse an old binary.
toolchain_fingerprint() {
  cc_version="$("$CC" --version)" || return 1
  if [ -n "$PCG_BIN" ] && [ "$PCG_NEED_LLD" = "1" ]; then
    build_linker="$PCG_BIN/ld.lld"
  else
    build_linker="$("$CC" -print-prog-name=ld)" || return 1
  fi
  if ! linker_version="$("$build_linker" --version 2>&1)" \
     && ! linker_version="$("$build_linker" -v 2>&1)"; then
    # Some Apple linkers print their version but fail without an input object.
    linker_path="$(command -v "$build_linker")" || return 1
    linker_version="$(hash_stream < "$linker_path")" || return 1
  fi
  printf '%s\n' "$(command -v "$CC")" "$cc_version" \
    "$build_linker" "$linker_version" | hash_stream | cut -d' ' -f1
}
FP_TOOLCHAIN="$(toolchain_fingerprint)" || exit 1
echo "build toolchain: $("$CC" --version | head -n 1) ($FP_TOOLCHAIN)"

toolchain_matches() {
  [ -f "$1" ] && [ "$(cat "$1")" = "$FP_TOOLCHAIN" ]
}

stamp_toolchain() {
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "$FP_TOOLCHAIN" > "$1.new.$$"
  mv "$1.new.$$" "$1"
}

promote_binary() {
  # An interruption after rename must not leave the old toolchain stamp beside
  # the new binary, even if the source fingerprint stayed unchanged.
  rm -f "$3" || return 1
  mv "$1" "$2"
}

# Names AND contents, REPO-RELATIVE, so an add/rename/delete registers as loudly as
# an edit and the stamp never bakes in an absolute worktree path.
#
# TWO fingerprints, because the value has two consumers with DIFFERENT scopes:
#
#   FP_FULL      = the emitter's OWN import closure + stdlib/**.mdk + runtime/*.c.
#                  Drives the stage-A rebuild-skip and the
#                  .medaka_emitter.srcstamp write, so its correct scope is
#                  "everything that can change the emitter binary" — no more and
#                  no less. The emitter links medaka_rt.c directly (see the clang
#                  invocation below), so a codegen-affecting runtime change — e.g.
#                  #57's floatToString formatting — must invalidate it (issue
#                  #182); stdlib/ is compiled INTO it (emit_graph passes
#                  $RUNTIME/$CORE and $STDLIB as a search root), so a
#                  stdlib/core.mdk edit must too (issue #2682 — it did not, and
#                  stage A reported "up-to-date" while the emitter kept the old
#                  prelude). Conversely compiler/tools/**, compiler/entries/**
#                  other than the emitter's own, and every other module OUTSIDE
#                  that closure cannot reach the emitter binary at all, and used
#                  to force a full ~4-minute rebuild for nothing (issue #2680).
#
#                  Computed by test/lib/emitter_fingerprint.sh. The closure itself
#                  comes from test/emitter_source_set.awk, a
#                  STATIC walker — this runs on the cold path with no ./medaka in
#                  existence, so it cannot ask the real loader. That makes it a
#                  reimplementation of driver.loader's resolution and therefore
#                  driftable: test/check_fingerprint_parity.sh diffs the walker's
#                  list against the loader's own graph
#                  (compiler/entries/module_closure_probe.mdk) on a built binary.
#                  And it FAILS CLOSED — any walker failure falls back to hashing
#                  the whole compiler tree, because an over-broad set costs one
#                  unnecessary rebuild while an under-broad one silently vouches
#                  for an emitter built from source that is no longer on disk.
#
#   FP_COMPILER  = compiler/**.mdk + stdlib/**.mdk.  Stamped into ./medaka by the
#                  generated provenance object (stage B) and recomputed at runtime by
#                  `liveSourceFingerprint` in compiler/driver/staleness_guard.mdk,
#                  which is documented as a byte-for-byte mirror hashing the
#                  SAME find expression. The baked value MUST match that live
#                  computation, else every ./medaka invocation warns "stale"
#                  (and hard-fails under MEDAKA_STRICT=1). stdlib/ is compiled
#                  INTO the CLI binary exactly as it is into the emitter (a
#                  compiler/*.mdk module can import stdlib/*.mdk per
#                  [T-STDLIB-IMPORT], and those imports get linked into
#                  medaka_cli.ll at stage B) — issue #2682's other half: a
#                  stdlib-only edit changed CLI behavior with the same "stage
#                  reported up-to-date" silence FP_FULL already fixed for the
#                  emitter, and SKIP_CLI_LINK_IF_FRESH would call the resulting
#                  binary fresh forever. runtime/*.c stays OUT (it is not
#                  Medaka source `liveSourceFingerprint` can read); do NOT fold
#                  it in without also editing medaka_cli.mdk.
#
# Both fingerprints exclude `*_test.mdk`: a test sibling (compiler/types/registry_test.mdk
# and peers) is never linked into the emitter or the CLI, so hashing one would make
# editing a test rebuild the compiler and — because the baked FP_COMPILER is recomputed
# at runtime — make every ./medaka invocation warn stale. staleness_guard.mdk's
# `liveSourceFingerprint` carries the identical exclusion and the same `find -H` walk (a symlinked
# `compiler/` or `stdlib/` is followed); the exclusion, `-H` and the sort must move together.
# FORCE_EMITTER_REBUILD=1 overrides the FP_FULL skip regardless.
src_fingerprint_compiler() {
  ( cd "$ROOT" && { find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print
      find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print
    } | LC_ALL=C sort | named_contents ) | hash_stream | cut -d' ' -f1
}

# Runtime C sources and headers are separate from FP_COMPILER, because
# `liveSourceFingerprint` (a Medaka mirror) cannot read C. Its one consumer is $CLI_KEY
# below: stage B LINKS $RT into ./medaka, so two trees differing only in an uncommitted
# runtime/medaka_rt.c produce different binaries while sharing a FP_COMPILER, a
# -O level, and a $BUILD_COMMIT (every dirty state collapses to the same `<sha>-dirty`).
# Keying the CLI on $FP_FULL instead would be correct but over-broad: the CLI cache
# would then miss on every compiler edit outside the emitter's own closure.
src_fingerprint_runtime() {
  ( cd "$ROOT" && find -H runtime \( -path runtime/bdwgc/prefix -o -path 'runtime/bdwgc/.prefix.*' \) -prune -o \( -name '*.c' -o -name '*.h' -o \( -path 'runtime/bdwgc/*' -type f \) \) -print | LC_ALL=C sort | named_contents ) | hash_stream | cut -d' ' -f1
}

# Both fingerprints are computed HERE — above the cold-start bootstrap — because the
# build cache below is keyed on them and must be able to answer "another tree already
# built this exact emitter" BEFORE the seed bootstrap runs, which is the single most
# expensive step on a fresh worktree. Neither computation needs a binary: they hash
# source files, and the FP_FULL closure walker is the static awk one for exactly this
# reason.
#
# BUILD_BEGAN is older than every fingerprint, so a source written since then may not
# be the one a fingerprint read (see sources_moved).
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BUILD_BEGAN="$WORK/began"
: > "$BUILD_BEGAN"
FP_FULL="$(src_fingerprint_full)"
FP_COMPILER="$(src_fingerprint_compiler)"
FP_RUNTIME="$(src_fingerprint_runtime)"
# Whether the sources just fingerprinted are a main commit's (test/lib/builder_share.sh):
# what a builder kept by this build may be said to be of. CI keeps no builder.
SOURCES_ON_MAIN=0
BUILDER_FROM_KIN=0
if [ -z "${CI:-}" ] && builder_sources_on_main "$ROOT"; then SOURCES_ON_MAIN=1; fi
# The sources that decide what code is generated for a given program and what
# runtime it is linked with: FP_BACKEND is the compiler's half, which decides the IR
# printed for a program, and FP_CODEGEN is that and runtime/. A builder stands in
# for this tree's own emitter when either is its own (see ONE STAGE).
backend_sources() {
  ( cd "$ROOT" && find -H compiler/backend compiler/ir -name '*.mdk' -not -name '*_test.mdk' -print \
    | LC_ALL=C sort | named_contents )
}
FP_BACKEND="$(backend_sources | hash_stream | cut -d' ' -f1)"
FP_CODEGEN="$( ( backend_sources; printf 'runtime %s\n' "$FP_RUNTIME" ) | hash_stream | cut -d' ' -f1 )"

# What the emitter and the CLI of this build may claim to be built from. Each is
# replaced when the claim would be false, and is what the binary carries and its
# .srcstamp records.
EMITTER_FP="$FP_FULL"
CLI_FP="$FP_COMPILER"

# Whether a source either binary is built from was written, added or removed after the
# fingerprints were taken. The build read some of them later than that, so a binary
# may hold source no fingerprint describes, even when the edit is since undone: hence
# the change time, which putting the old file back does not restore.
sources_moved() {
  [ -n "$(cd "$ROOT" && find -H compiler stdlib -name '*.mdk' -not -name '*_test.mdk' -cnewer "$BUILD_BEGAN" -print)" ] \
    || [ "$(src_fingerprint_compiler)" != "$FP_COMPILER" ] \
    || runtime_moved
}

# The same for runtime/ alone, which each link compiles after the stamp it links in
# was written. runtime/bdwgc's build directories are this script's output.
runtime_moved() {
  [ -n "$(cd "$ROOT" && find -H runtime \( -path runtime/bdwgc/prefix -o -path 'runtime/bdwgc/.prefix.*' \) -prune -o -type f \( -name '*.c' -o -name '*.h' -o -path 'runtime/bdwgc/*' \) -cnewer "$BUILD_BEGAN" -print)" ] \
    || [ "$(src_fingerprint_runtime)" != "$FP_RUNTIME" ]
}

# VERSION PROVENANCE (issue #74 W8): commit + build date baked alongside
# FP_COMPILER below, at the SAME clang link, so `medaka --version` can report
# where a binary came from. Both degrade to empty on failure (a `.git`-less
# dist tarball, or no `git`/`date` in PATH) — never error the build. Portable
# across [B-DUAL-PLATFORM]: `git rev-parse --short` and `date -u +%Y-%m-%d`
# behave identically on GNU/Linux and BSD/macOS.
BUILD_COMMIT=""
if command -v git >/dev/null 2>&1 && [ -e "$ROOT/.git" ]; then
  BUILD_COMMIT="$(cd "$ROOT" && git rev-parse --short HEAD 2>/dev/null)"
  # #2514 review F-12: a modified tree otherwise reports a clean commit,
  # which is exactly backwards for a field whose only purpose is triaging bug
  # reports ("bug reports are useless without it", the S-3 mission this
  # provenance string exists for) — a `-dirty` suffix is the difference
  # between a usable and a misleading answer for every local/dev build.
  if [ -n "$BUILD_COMMIT" ] && [ -n "$(cd "$ROOT" && git status --porcelain 2>/dev/null)" ]; then
    BUILD_COMMIT="${BUILD_COMMIT}-dirty"
  fi
fi
BUILD_DATE="$(date -u +%Y-%m-%d 2>/dev/null)"

# ---- Resolve GC flags ----------------------------------------------------------
# Same order and the same archive choice as detectGC in compiler/driver/find_libgc.mdk:
# GC_PREFIX, then the vendored libgc (runtime/bdwgc/build.sh builds it and prints
# its prefix), then pkg-config, then brew, then a bare -lgc probe. An install that
# ships libgc.a links the archive, so the linker resolves libgc's thread-local
# free-list lookup and its internal calls directly instead of through the PLT and
# __tls_get_addr, a cost every allocation pays (#503). The archive is taken only if
# a probe program links against it; one that cannot be linked (non-PIC, or built
# for another toolchain's LTO) keeps `-lgc`. GC_LINK records which was chosen and
# is part of both build-cache keys below. Resolved here, before the cache lookup;
# a host with no libgc at all exits 2 now rather than after the cold bootstrap.
GC_ARCHIVE=""
GC_ARCHIVE_LIBS=""
GC_VENDORED=""
if [ -z "${GC_PREFIX:-}" ] && ! GC_VENDORED="$(sh "$ROOT/runtime/bdwgc/build.sh")"; then
  echo "WARNING: the vendored libgc (runtime/bdwgc) did not build; linking the system libgc instead" >&2
  GC_VENDORED=""
fi
if [ -n "${GC_PREFIX:-}" ]; then
  if [ ! -f "$GC_PREFIX/include/gc.h" ]; then
    echo "libgc (bdw-gc) not found under GC_PREFIX=$GC_PREFIX — skipping"; exit 2
  fi
  GC_CFLAGS="-I$GC_PREFIX/include"; GC_LIBS="-L$GC_PREFIX/lib -lgc"
  GC_ARCHIVE="$GC_PREFIX/lib/libgc.a"; GC_ARCHIVE_LIBS="$GC_ARCHIVE"
elif [ -n "$GC_VENDORED" ]; then
  GC_CFLAGS="-I$GC_VENDORED/include"; GC_LIBS="-L$GC_VENDORED/lib -lgc"
  GC_ARCHIVE="$GC_VENDORED/lib/libgc.a"; GC_ARCHIVE_LIBS="$GC_ARCHIVE"
elif command -v pkg-config >/dev/null 2>&1 && pkg-config --exists bdw-gc 2>/dev/null; then
  GC_CFLAGS="$(pkg-config --cflags bdw-gc)"; GC_LIBS="$(pkg-config --libs bdw-gc)"
  GC_ARCHIVE="$(pkg-config --variable=libdir bdw-gc)/libgc.a"
  for _t in $(pkg-config --static --libs bdw-gc); do
    [ "$_t" = "-lgc" ] && _t="$GC_ARCHIVE"
    GC_ARCHIVE_LIBS="$GC_ARCHIVE_LIBS $_t"
  done
elif GC_BREW="$(brew --prefix bdw-gc 2>/dev/null)" && [ -n "$GC_BREW" ] && [ -f "$GC_BREW/include/gc.h" ]; then
  GC_CFLAGS="-I$GC_BREW/include"; GC_LIBS="-L$GC_BREW/lib -lgc"
  GC_ARCHIVE="$GC_BREW/lib/libgc.a"; GC_ARCHIVE_LIBS="$GC_ARCHIVE"
elif printf '#include <gc.h>\nint main(void){return 0;}\n' | "$CC" -x c - -lgc -o /dev/null 2>/dev/null; then
  GC_CFLAGS=""; GC_LIBS="-lgc"
else
  echo "libgc (bdw-gc) not found — skipping (opt-in; install bdw-gc or set GC_PREFIX)"; exit 2
fi
GC_LINK="shared"
if [ -n "$GC_ARCHIVE" ] && [ -f "$GC_ARCHIVE" ] \
   && printf '#include <gc.h>\nint main(void){GC_INIT();return GC_MALLOC(16)==0;}\n' \
      | "$CC" -pthread $GC_CFLAGS -x c - -x none $GC_ARCHIVE_LIBS -o /dev/null 2>/dev/null; then
  GC_LIBS="$GC_ARCHIVE_LIBS"
  # The archive's checksum, not just "static": the vendored, a GC_PREFIX and the
  # system libgc.a link different collectors into the same-looking binary.
  GC_LINK="static$(cksum < "$GC_ARCHIVE" | cut -d' ' -f1)"
fi

# ---- BUILD CACHE: a binary another tree already built, keyed on its provenance ---
# (issue #2683.) A fresh worktree at a commit some other tree has already built pays a
# file copy instead of the ~350 s cold bootstrap. The cache is a pure ACCELERATOR: on
# a miss, a missing/unwritable cache dir, or an entry that fails validation, the script
# takes exactly the path it took before this section existed.
#
# The key is the fingerprint that already decides what the binary IS — FP_FULL for the
# emitter, FP_COMPILER for the CLI — plus the build-variant inputs that are NOT source
# and therefore not in either fingerprint:
#   * the clang -O level, which is genuinely different codegen;
#   * $PCG_MODE, on BOTH keys — the codegen PATH and its partition count (see
#     "PARALLEL CODEGEN" above). `plain` and `thinlto-8` are different codegen of
#     the same IR at the same -O level, so the two produce binaries that behave
#     identically but are not the same bytes. Without this component a box that
#     flipped MEDAKA_PARALLEL_CODEGEN, or one that simply has the LLVM tools where
#     another does not, would serve the other path's binary under this path's key —
#     and any later measurement of the two paths against each other would be
#     comparing one binary to itself. Both links take the path now, so both keys
#     carry it; the CLI key's former literal `plain` tag described a CLI link that
#     no longer exists.
#   * $GC_LINK, on BOTH keys — whether libgc was linked from its archive or as a
#     shared library, and for an archive its checksum. FP_FULL and FP_COMPILER
#     cover neither this script nor the install it found, so without it a cache
#     would serve a static binary to a shared build, or the reverse, or a binary
#     holding one libgc to a build against another.
#   * $FP_TOOLCHAIN, on BOTH keys — compiler and linker paths and versions. The
#     CLI combines it with the runtime digest to stay within filename limits.
#   * for the CLI only, $BUILD_COMMIT and $BUILD_DATE, which stage B stamps in
#     alongside the fingerprint. Two commits can share one
#     FP_COMPILER (a docs-only commit does), so keying on the fingerprint alone would
#     serve a binary whose `medaka --version` names a commit it was not built at —
#     the exact triage field #2514 F-12 added the `-dirty` suffix to keep honest.
#     The emitter bakes no such string, so its key stays purely source-derived and
#     hits across commits and days; it is also the expensive half.
#   * for the CLI only, $FP_RUNTIME — stage B links runtime/medaka_rt.c into ./medaka,
#     and FP_COMPILER does not cover it. $BUILD_COMMIT cannot stand in: it renders every
#     uncommitted tree state as one `<sha>-dirty` string, so without this component two
#     worktrees at the same commit with different uncommitted runtime edits share a key.
#     The emitter half needs no equivalent: $FP_FULL already folds runtime/*.c in.
#
# Storage lives under $MEDAKA_SCRATCH (the Makefile's own default, redeclared here
# because the Makefile exports only TMPDIR) and never under /tmp, which is a RAM-backed
# tmpfs on the dev box — a cache that evaporates under memory pressure is not a cache.
# Set MEDAKA_BUILD_CACHE_DIR= (empty) to disable reads and writes entirely.
MEDAKA_SCRATCH="${MEDAKA_SCRATCH:-/var/tmp/medaka-scratch}"
CACHE_DIR="${MEDAKA_BUILD_CACHE_DIR-$MEDAKA_SCRATCH/medaka-build-cache}"
# build_said TEXT: add TEXT to the line this build leaves in the box's notes when it
# ends (build_line): how many stages it took and why, what the cache gave it, and how
# long each part ran. BUILD_T0 is the script's first second.
build_said() { BUILD_SAID="$BUILD_SAID$1; "; }
if [ "$HASH_KIND" = cksum ] && [ -n "$CACHE_DIR" ]; then
  echo "build cache: disabled (no sha256sum or shasum; the cksum floor is too weak to key cached binaries)."
  CACHE_DIR=
fi
# Entry count, not total bytes: every entry is one compiler binary of roughly the same
# size (measured on this box: emitter entries ~3 MB, CLI entries ~6.6 MB), so a count
# is a size proxy that needs no per-file `stat` (whose flags differ between Linux and
# macOS — [B-DUAL-PLATFORM]).
#
# 8 was the accidental default entry_map size, not a chosen capacity, and it costs
# real work: a single cold build at one commit populated an emitter entry and a CLI
# entry and, because $CACHE_DIR is shared across every worktree and every session on
# this box, that alone pushed the combined count over 8 and evicted two entries
# another session still needed (#2781) — the eviction is real even though nothing in
# THIS session's own history looks unusual. Entries are cheap (single digits of MB
# each; dozens of them are a rounding error against 32 GB), so the deliberate policy
# is to size for concurrent multi-session use rather than a single serial build: 32
# holds several sessions' worth of emitter + CLI entries (each session can add more
# than one of each across -O levels / codegen modes) with room to spare.
CACHE_MAX="${MEDAKA_BUILD_CACHE_MAX:-32}"

# Filename-safe rendering of a key component (hex digests and -O flags already are;
# $BUILD_COMMIT/$BUILD_DATE come from git/date and could in principle not be).
cache_tag() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# The -O defaults are spelled the same way the two clang invocations spell them, so a
# key can never claim an optimization level the link did not use.
# Keyed on the codegen mode the build actually used, which is not always the one
# chosen up front: marker-less stage-A IR degrades to thinlto-nomark-1 and produces a
# different binary, so it must not be stored under the name of a partitioned one.
emitter_key_for() {
  printf 'emitter-%s-%s-%s-gc%s-%s' "$(cache_tag "$FP_FULL")" "$(cache_tag "${EMITTER_OPT:--O2}")" "$(cache_tag "$1")" "$GC_LINK" "$FP_TOOLCHAIN"
}
EMITTER_KEY="$(emitter_key_for "$PCG_MODE")"
# cli_recipe_for: what ./medaka's behaviour comes from. cli_key_for adds the commit
# and the date the binary carries and prints for --version.
cli_recipe_for() {
  printf 'medaka-%s-%s-%s-%s-gc%s' "$(cache_tag "$FP_COMPILER")" \
    "$(printf '%s\n' "$FP_RUNTIME" "$FP_TOOLCHAIN" | hash_stream | cut -d' ' -f1)" \
    "$(cache_tag "${CLI_OPT:--O2}")" "$(cache_tag "$1")" "$GC_LINK"
}
cli_key_for() {
  printf '%s-%s-%s' "$(cli_recipe_for "$1")" "$(cache_tag "$BUILD_COMMIT")" "$(cache_tag "$BUILD_DATE")"
}
CLI_KEY="$(cli_key_for "$PCG_MODE")"
CLI_RECIPE="$(cli_recipe_for "$PCG_MODE")"
# A one-stage ./medaka is the same compiler in other machine code. It is stored under
# a key of its own, so a two-stage build is never served one; a one-stage build takes
# either.
CLI_KEY_ONE=""
[ -n "$CLI_KEY" ] && CLI_KEY_ONE="$CLI_KEY-one"
# A BUILDER FOR A TREE THAT HAS NONE (see ONE STAGE). A tree with no builder, or one
# whose builder has another code generator, would take two stages, and a new worktree
# with sources the box has not built would first bootstrap from the seed: 4:48 and 512
# CPU-seconds on 2026-12-22 with every partition already compiled. Any `medaka` with
# this tree's code generator can compile it instead, so a two-stage build stores its
# ./medaka under FP_CODEGEN, with the stdlib package it was linked with and that
# package's key, and a tree in need takes the three: 2:06 and 138 CPU-seconds for the
# same tree with one module edited.
#
# The stored binary's front end compiles other trees, so only a tree whose compiler,
# stdlib and runtime are those of a commit the merge queue tested stores one
# (builder_sources_on_main, test/lib/builder_share.sh). The key holds the link and
# toolchain the binary was built with, because it has to run here.
#
# When the box stores none for this tree's code generator and no worktree hands one
# (builder_from_kin), an edited tree takes the stored builder the box used last
# (builder_take_last). It is the binary a cold start would compile stage A with, and
# here it compiles ./medaka instead, held to the comparison every builder of another
# code generator is held to (see THE CODE GENERATOR IN ONE STAGE).
BUILDER_TAIL="$(cache_tag "${CLI_OPT:--O2}")-$(cache_tag "$PCG_MODE")-gc$GC_LINK-$FP_TOOLCHAIN"
BUILDER_KEY="builder-g$BUILDER_GENERATION-$(cache_tag "$FP_CODEGEN")-$BUILDER_TAIL"

# builder_put: store $OUT, the kept package and its key as the entry $BUILDER_KEY,
# unless there is one. One archive, so that a tree takes all of it or none.
#
# The record of the emission that made $OUT goes in as well (see THE RECORD THAT GOES
# WITH A BINARY): a tree that takes the builder has no record under the builder's
# name, and its next emission would be of the whole program. The pair is this
# build's when it emitted, and the one that came with the binary when the cache gave
# it. A build with neither stores the builder without one.
builder_put() {
  [ -n "$CACHE_DIR" ] && [ ! -f "$CACHE_DIR/$BUILDER_KEY.bin" ] && [ -s "$PKG_KEEP_DIR/package.o" ] || return 0
  _bp="$BUILDER_DIR/put.$$"
  rm -rf "$_bp" "$_bp.tar"
  mkdir -p "$_bp" || return 0
  for _bp_from in "$UNIT_DIR" "$BASE_RECORD_DIR"; do
    if ls "$_bp_from"/base-*.rec >/dev/null 2>&1; then
      cp "$_bp_from"/base-*.rec "$_bp_from"/base-*.ll "$_bp/" 2>/dev/null || rm -f "$_bp"/base-*
      break
    fi
  done
  if cp "$OUT" "$_bp/medaka_emitter" && cp "$PKG_KEEP_DIR/package.o" "$_bp/package.o" \
     && { cp "$PKG_KEEP_DIR/key" "$_bp/key" 2>/dev/null || : > "$_bp/key"; } \
     && ( cd "$_bp" && tar -cf "$_bp.tar" medaka_emitter package.o key $(ls base-*.rec base-*.ll 2>/dev/null) ) 2>/dev/null; then
    cache_put "$BUILDER_KEY" "$_bp.tar"
  fi
  rm -rf "$_bp" "$_bp.tar"
  return 0
}

# builder_first_emitter: install the newest stored builder that runs here, whatever
# its code generator, as $EMITTER with no stamp. Sets FIRST_EMITTER_KEY.
builder_first_emitter() {
  [ -n "$CACHE_DIR" ] || return 1
  _bf="$(ls -t "$CACHE_DIR"/builder-*-"$BUILDER_TAIL".bin 2>/dev/null | head -n 1)"
  [ -n "$_bf" ] || return 1
  FIRST_EMITTER_KEY="$(basename "${_bf%.bin}")"
  _bfd="$ROOT/.medaka/first-emitter.$$"
  _bf_ok=0
  rm -rf "$_bfd"
  mkdir -p "$_bfd" || return 1
  if cache_get "$FIRST_EMITTER_KEY" "$_bfd/entry.tar" "$_bfd/no-stamp" \
     && tar -xf "$_bfd/entry.tar" -C "$_bfd" medaka_emitter 2>/dev/null && [ -s "$_bfd/medaka_emitter" ] \
     && chmod +x "$_bfd/medaka_emitter" && rm -f "$SRC_STAMP" && mv "$_bfd/medaka_emitter" "$EMITTER"; then
    _bf_ok=1
  fi
  rm -rf "$_bfd"
  [ "$_bf_ok" = 1 ]
}

# builder_take KEY CODEGEN: install the entry KEY, stored under the code generator
# CODEGEN, as this tree's builder. The package comes with it when the tree keeps
# none, under the key it was emitted for, so a tree whose emitter sources are the
# storing tree's links it as its own. An entry of another code generator than this
# tree's is stamped as what it is: the build then holds it to THE CODE GENERATOR IN
# ONE STAGE, as it does a builder the tree kept from before its code generator moved.
builder_take() {
  _bt_key="$1"; _bt_codegen="$2"
  _bt="$BUILDER_DIR/take.$$"
  _bt_ok=0
  rm -rf "$_bt"
  mkdir -p "$_bt" "$PKG_KEEP_DIR" || return 1
  rm -f "$BUILDER_STAMP" "$BUILDER_BACKEND_STAMP" "$BUILDER_SOURCES_STAMP" "$BUILDER_UNTRIED"
  if cache_get "$_bt_key" "$_bt/entry.tar" "$BUILDER_STAMP" \
     && tar -xf "$_bt/entry.tar" -C "$_bt" medaka_emitter package.o key 2>/dev/null \
     && [ -s "$_bt/medaka_emitter" ] && [ -s "$_bt/package.o" ]; then
    # A key the tree keeps says its package is the text this tree's emitter prints,
    # which a build takes as said of its builder too: every build since that key
    # compared the two, or had a builder with this tree's passes. Of a builder that
    # arrives with another code generator it says nothing, so the key goes and the
    # first build by it compares.
    [ "$_bt_codegen" = "$FP_CODEGEN" ] || rm -f "$PKG_KEEP_DIR/key" "$PKG_KEEP_RUNTIME"
    if [ ! -s "$PKG_KEEP_DIR/package.o" ]; then
      rm -f "$PKG_KEEP_DIR/key" "$PKG_KEEP_RUNTIME"
      mv "$_bt/package.o" "$PKG_KEEP_DIR/package.o" || { rm -rf "$_bt"; return 1; }
      if [ "$_bt_codegen" = "$FP_CODEGEN" ]; then
        [ ! -s "$_bt/key" ] || mv "$_bt/key" "$PKG_KEEP_DIR/key"
        # The entry is keyed on this tree's runtime/ (BUILDER_KEY).
        printf '%s\n' "$FP_RUNTIME" > "$PKG_KEEP_RUNTIME"
      fi
    fi
    chmod +x "$_bt/medaka_emitter" && mv "$_bt/medaka_emitter" "$BUILDER" \
      && { [ "$_bt_codegen" != "$FP_CODEGEN" ] || printf '%s\n' "$FP_BACKEND" > "$BUILDER_BACKEND_STAMP"; } \
      && { [ "$_bt_codegen" = "$FP_CODEGEN" ] || : > "$BUILDER_UNTRIED"; } \
      && printf '%s\n' "$BUILDER_GENERATION" > "$BUILDER_GENERATION_STAMP" \
      && printf '%s\n' "$_bt_codegen" > "$BUILDER_STAMP" && _bt_ok=1
    [ "$_bt_ok" != 1 ] || builder_main_stamp
    # The record that came with it, for this tree's first emission by it.
    _bt_pair="$(tar -tf "$_bt/entry.tar" 2>/dev/null | grep '^base-[0-9a-f]*\.rec$\|^base-[0-9a-f]*\.ll$' | tr '\n' ' ')"
    if [ "$_bt_ok" = 1 ] && [ -n "$_bt_pair" ] && mkdir -p "$_bt/pair" \
       && tar -xf "$_bt/entry.tar" -C "$_bt/pair" $_bt_pair 2>/dev/null; then
      rm -rf "$BASE_RECORD_DIR"
      mv "$_bt/pair" "$BASE_RECORD_DIR" 2>/dev/null || true
    fi
  fi
  rm -rf "$_bt"
  [ "$_bt_ok" = 1 ]
}

# builder_take_last: install the stored builder of this generation the box used
# last, as this tree's builder (builder_stored_other, test/lib/builder_share.sh,
# which says why that one). Its code generator is another than this tree's: the
# caller asked for this tree's own first. MEDAKA_BUILDER_LAST=0 turns it off.
builder_take_last() {
  [ "${MEDAKA_BUILDER_LAST:-1}" != "0" ] && [ -n "$CACHE_DIR" ] || return 1
  _bl_head="builder-g$BUILDER_GENERATION-"
  LAST_BUILDER_KEY="$(builder_stored_other "$CACHE_DIR" "$_bl_head" "$BUILDER_TAIL" "$(cache_tag "$FP_CODEGEN")")" || return 1
  _bl_codegen="${LAST_BUILDER_KEY#"$_bl_head"}"
  _bl_codegen="${_bl_codegen%"-$BUILDER_TAIL"}"
  [ -n "$_bl_codegen" ] || return 1
  builder_take "$LAST_BUILDER_KEY" "$_bl_codegen"
}

# Each entry is two files: <key>.bin (the binary) and <key>.sha (the digest of exactly
# those stored bytes). Validation recomputes the digest BEFORE the entry is copied
# anywhere, so a truncated or half-written entry is detected and discarded rather than
# installed as $EMITTER/$OUT — issue #2233's regression was precisely "a truncated
# entry bricks the next build", and the fallback below must therefore be a real build
# in the SAME invocation, not a warning and an exit.
cache_get() {
  _k="$1"; _dest="$2"; _stamp="$3"
  [ -n "$CACHE_DIR" ] || return 1
  [ -n "$_k" ] || return 1
  _ent="$CACHE_DIR/$_k.bin"; _sha="$CACHE_DIR/$_k.sha"
  if ! { [ -f "$_ent" ] && [ -f "$_sha" ]; }; then
    # Distinguish "never built at this key" from "was built and cached here, then
    # evicted for space" (#2781) — the two report identically otherwise, and a
    # session has no way to tell why its 1 s hit became a 90 s rebuild.
    # cache_evict() leaves a tombstone behind for exactly this read.
    if [ -f "$CACHE_DIR/$_k.evicted" ]; then
      echo "  build cache: entry $_k was evicted earlier (cache is capped at $CACHE_MAX entries) — building for real."
    else
      echo "  build cache: no entry for $_k yet — building for real."
    fi
    return 1
  fi
  rm -f "$CACHE_DIR/$_k.evicted" 2>/dev/null || true
  _want="$(cat "$_sha" 2>/dev/null)"
  [ -n "$_want" ] || return 1
  _got="$(hash_stream < "$_ent" 2>/dev/null | cut -d' ' -f1)"
  if [ -z "$_got" ] || [ "$_got" != "$_want" ]; then
    echo "  build cache: entry $_k is corrupt or truncated (digest mismatch) — discarding it and building for real."
    rm -f "$_ent" "$_sha"
    return 1
  fi
  # Same stage-beside-then-atomic-mv discipline as $EMITTER/$OUT (issue #1141): a
  # concurrent build in this worktree must never observe a partially-copied binary at
  # the final path.
  _new="$_dest.new.$$"
  rm -f "$_new"
  cp "$_ent" "$_new" 2>/dev/null || { rm -f "$_new"; return 1; }
  chmod +x "$_new" 2>/dev/null || true
  promote_binary "$_new" "$_dest" "$_stamp" 2>/dev/null || { rm -f "$_new"; return 1; }
  touch "$_ent" "$_sha" 2>/dev/null || true   # recency, for the eviction order below
  return 0
}

# Populate. Called ONLY after a stage genuinely built a fresh binary — a cache hit
# re-writes nothing. Failures here are silent and non-fatal: a cache that cannot be
# written must not fail a build that has already succeeded.
cache_put() {
  _k="$1"; _src="$2"
  [ -n "$CACHE_DIR" ] || return 0
  mkdir -p "$CACHE_DIR" 2>/dev/null || return 0
  _ent="$CACHE_DIR/$_k.bin"; _sha="$CACHE_DIR/$_k.sha"
  # Already stored and intact: leave it alone rather than churning a file other builds
  # may be reading.
  if [ -f "$_ent" ] && [ -f "$_sha" ] \
     && [ "$(hash_stream < "$_ent" 2>/dev/null | cut -d' ' -f1)" = "$(cat "$_sha" 2>/dev/null)" ]; then
    return 0
  fi
  _entn="$_ent.new.$$"; _shan="$_sha.new.$$"
  rm -f "$_entn" "$_shan"
  cp "$_src" "$_entn" 2>/dev/null || { rm -f "$_entn"; return 0; }
  # Digest the STORED copy, not the source: the digest must certify the bytes a future
  # reader will actually read.
  _h="$(hash_stream < "$_entn" 2>/dev/null | cut -d' ' -f1)"
  [ -n "$_h" ] || { rm -f "$_entn"; return 0; }
  printf '%s\n' "$_h" > "$_shan" 2>/dev/null || { rm -f "$_entn" "$_shan"; return 0; }
  # Retire any stale digest first, then publish binary then digest: every intermediate
  # state a concurrent reader can observe is either "no digest" or "digest matches the
  # binary beside it", i.e. a clean miss or a valid hit, never a mismatched pair.
  rm -f "$_sha"
  mv "$_entn" "$_ent" 2>/dev/null && mv "$_shan" "$_sha" 2>/dev/null || { rm -f "$_entn" "$_shan"; return 0; }
  rm -f "$CACHE_DIR/$_k.evicted" 2>/dev/null || true   # this key is live again
  echo "  build cache: stored $_k."
  cache_evict
}

# Opportunistic eviction on write (no cron, no separate script — every stray .sh in the
# tree is a `make preflight` gate candidate, [WEB-SH-IS-A-GATE]). Newest-first listing,
# drop everything past $CACHE_MAX; cache_get touches an entry it serves, so the order is
# least-recently-USED, not merely oldest-written.
cache_evict() {
  [ -n "$CACHE_DIR" ] || return 0
  # Same hygiene as the $ROOT sweep near the top: a build killed between staging an
  # entry and promoting it leaves a per-PID orphan that nothing else will ever claim.
  find "$CACHE_DIR" -maxdepth 1 -name '*.new.*' -mtime +1 -delete 2>/dev/null || true
  # Tombstones from earlier evictions are what makes a later miss distinguishable
  # (see cache_get); sweep ones old enough that no session still mid-build could
  # plausibly consult them, so they don't accumulate forever.
  find "$CACHE_DIR" -maxdepth 1 -name '*.evicted' -mtime +7 -delete 2>/dev/null || true
  ls -t "$CACHE_DIR"/*.bin 2>/dev/null | {
    _n=0
    _b=0
    while IFS= read -r _e; do
      # A builder is one entry that every tree with its code generator shares, so
      # builders are counted apart: the churn of per-tree binaries must not evict
      # them. The four most recently taken stay.
      case "$(basename "$_e")" in
        builder-*) _b=$((_b + 1)); [ "$_b" -le 4 ] && continue ;;
        *) _n=$((_n + 1)); [ "$_n" -le "$CACHE_MAX" ] && continue ;;
      esac
      _key="$(basename "${_e%.bin}")"
      rm -f "$_e" "${_e%.bin}.sha" "${_e%.bin}.record.tar"
      # Leave a tombstone so a future cache_get miss on this exact key can report
      # "evicted" rather than "never built" — the two look identical otherwise, and
      # only this call site knows which one just happened (#2781).
      touch "$CACHE_DIR/$_key.evicted" 2>/dev/null || true
      echo "  build cache: evicted $_key (cache is capped at $CACHE_MAX entries)."
    done
  }
  return 0
}

# The emitter read, deliberately AHEAD of the cold-start bootstrap: on a fresh worktree
# a hit skips both the seed bootstrap and the stage-A rebuild. Not consulted when
# FORCE_EMITTER_REBUILD=1 (that flag exists to force a real rebuild) nor when the local
# emitter is already provably current (nothing to gain). On a hit we write $SRC_STAMP
# immediately so the emitter carries the same provenance a real stage A would have left
# it, and stage A's existing skip arm then fires on it.
EMITTER_STAMP_FP=""
[ -f "$SRC_STAMP" ] && EMITTER_STAMP_FP="$(cat "$SRC_STAMP" 2>/dev/null)"
if [ "$FORCE_EMITTER_REBUILD" != "1" ] \
   && ! { [ -x "$EMITTER" ] && [ "$EMITTER_STAMP_FP" = "$FP_FULL" ] && toolchain_matches "$EMITTER_TOOLCHAIN_STAMP"; } \
   && cache_get "$EMITTER_KEY" "$EMITTER" "$EMITTER_TOOLCHAIN_STAMP"; then
  echo "stage A: emitter restored from build cache ($EMITTER_KEY) — no seed bootstrap, no rebuild."
  build_said "the emitter came from the cache"
  STAMP_NEW="$SRC_STAMP.new.$$"
  printf '%s\n' "$FP_FULL" > "$STAMP_NEW"
  mv "$STAMP_NEW" "$SRC_STAMP"
  stamp_toolchain "$EMITTER_TOOLCHAIN_STAMP"
fi

# ---- COLD START: no native emitter yet -> bootstrap emitter_v0 from the seed ----
# Tolerant: a lagging committed seed must NOT abort the build (it builds a working
# emitter_v0 from the current-source re-emission, which then compiles current source).
cold_start() {
if [ ! -x "$EMITTER" ]; then
  rm -f "$EMITTER_TOOLCHAIN_STAMP" || exit 1
  # The first emitter only has to compile this tree's emitter once: stage A rebuilds
  # it from current source, and an emitter too old for that source, or for this
  # runtime's ABI, is replaced from the seed there (reseed_emitter). A stored
  # builder is a tested `medaka` and is the emitter under that name, so it serves,
  # and the seed's compile and emit (92 CPU-s, see below) are not run. CI starts
  # from the seed.
  if [ -z "${CI:-}" ] && builder_first_emitter; then
    echo "cold start: no $EMITTER; the first emitter is a stored builder ($FIRST_EMITTER_KEY), and stage A rebuilds it from this tree's source."
    build_said "cold start by a stored builder"
    return 0
  fi
  echo "cold start: no $EMITTER — bootstrapping emitter_v0 from the gzipped seed (tolerant) ..."
  build_said "cold start from the seed"
  # -O0: this emitter runs once, to compile $OUT (see THE SEED'S EMITTER) or, when
  # stage A is asked for, to compile the emitter that does.  Its compile plus one
  # emit of the emitter's graph cost 92 CPU-s at -O0, 135 at -O1 and 164 at -O2, on
  # 2026-12-22.
  SEED_TOLERANT=1 EMITTER_OPT="${EMITTER_OPT:--O0}" sh "$ROOT/test/bootstrap_from_seed.sh" "$EMITTER" tolerant
  rc=$?
  if [ "$rc" = 2 ]; then echo "skipping (clang/libgc absent)"; exit 2; fi
  if [ "$rc" != 0 ] || [ ! -x "$EMITTER" ]; then
    echo "FAIL: cold bootstrap did not produce $EMITTER"; exit 1
  fi
  FROM_SEED=1
fi
}

# ---- THE SEED'S EMITTER ------------------------------------------------------------
# test/bootstrap_from_seed.sh leaves an emitter the seed compiled from THIS tree's
# source: this tree's code generator, in machine code the seed's code generator made.
# It prints the IR this tree's own stage-A emitter prints, so it compiles $OUT, and
# stage A, which would only compile the emitter a second time, is not taken:
#
#   seed -> emitter (this source, by the seed) -> medaka (this source, by this source)
#
# $OUT then takes the emitter's name, as after a one-stage build.  FROM_SEED says
# the emitter in place is such a one: the cold start above made it, or the caller
# says so (MEDAKA_EMITTER_FROM_SEED=1: the seed step of CI's build job makes it at
# this commit, with no stamp).  FORCE_EMITTER_REBUILD=1 takes
# stage A all the same.
FROM_SEED=0
[ "${MEDAKA_EMITTER_FROM_SEED:-}" = "1" ] && [ -x "$EMITTER" ] && FROM_SEED=1
SEED_STAGE=0

# ---- THE CODE GENERATOR IN ONE STAGE --------------------------------------------
#
# A builder whose code generator is not this tree's is still taken for one stage.
# What that assumes is that it prints the IR this tree's own emitter would, and the
# assumption is checked on a program the build emits anyway. The binary a one-stage
# build links is this tree's emitter, passes and runtime included, and it emits the
# stdlib package; the builder emits the package too, beside the link, from the same
# sources. When the two texts differ the build starts again with two stages. When
# they are the same, 20 MB of IR came out the same from both code generators, the
# package linked is the text both print, and ./medaka stands: its behaviour is this
# tree's source, and its own machine code is the builder's, as after any one-stage
# build.
#
# The check is made in every build whose builder has other passes (compiler/backend,
# compiler/ir) than this tree's: a stdlib edit may bring the first use of what the
# two lower differently. For a builder that differs in runtime/ alone it is made
# once: an emitter is a program on the runtime (it prints a float literal with the
# runtime's `floatToString`, for one), and $PKG_KEEP_RUNTIME names the runtime the
# two last printed the same package on.
#
# The texts also differ when the builder's front end and this tree's lower the
# stdlib differently, which is no fault of the code generator. Two stages are right
# then too: they are what gives the tree's own lowering.
#
# What one stage leaves untried is this tree's code generator on the compiler's own
# source. MEDAKA_TWO_STAGE=1 asks for that, and CI always takes it.
#
# builder_same_passes: the kept builder's compiler/backend and compiler/ir are this
# tree's. A builder whose stamp names the whole code generator gets the stamp of the
# half.
builder_same_passes() {
  [ -x "$BUILDER" ] || return 1
  if [ "$(cat "$BUILDER_STAMP" 2>/dev/null)" = "$FP_CODEGEN" ]; then
    [ "$(cat "$BUILDER_BACKEND_STAMP" 2>/dev/null)" = "$FP_BACKEND" ] \
      || printf '%s\n' "$FP_BACKEND" > "$BUILDER_BACKEND_STAMP"
    return 0
  fi
  [ "$(cat "$BUILDER_BACKEND_STAMP" 2>/dev/null)" = "$FP_BACKEND" ]
}

# BUILDER_OLD: the kept builder is of an earlier generation, or of none (see THE
# BUILDER'S GENERATION), in a build that may leave a builder behind.
BUILDER_OLD=0
BUILDER_KEPT_GENERATION="$(cat "$BUILDER_GENERATION_STAMP" 2>/dev/null)"
case "$BUILDER_KEPT_GENERATION" in
  ''|*[!0-9]*) BUILDER_KEPT_GENERATION=0 ;;
esac
if [ -x "$BUILDER" ] && [ -z "${CI:-}" ] && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] \
   && [ "$BUILDER_KEPT_GENERATION" -lt "$BUILDER_GENERATION" ]; then
  BUILDER_OLD=1
fi

# codegen_unvouched: the builder's code generator is not this tree's, and nothing
# yet says the two print the same package from these sources.
BUILDER_SAME_PASSES=0
builder_same_passes && BUILDER_SAME_PASSES=1
codegen_unvouched() {
  [ "$(cat "$BUILDER_STAMP" 2>/dev/null)" != "$FP_CODEGEN" ] || return 1
  [ "$BUILDER_SAME_PASSES" != "1" ] || [ "$(cat "$PKG_KEEP_RUNTIME" 2>/dev/null)" != "$FP_RUNTIME" ]
}

# builder_from_kin: install the builder of a worktree on this tree's line of work
# (builder_kin, test/lib/builder_share.sh, which states who counts and why), with the
# package that tree keeps and the pair of its last emission.
#
# The other tree may be building, or may have moved since it was chosen, so what is
# copied is judged again and by what was read around the copy: its stamps must name
# this tree's code generator and generation and read the same before and after (the
# other tree's script removes a builder's stamps before it replaces the builder and
# writes them after, and does the same with the package's key), its HEAD is asked of
# builder_kin_basis again, and a `main` stamp counts only when it holds the digest of
# the binary that was copied. A script from before the stamp leaves it beside a
# builder it replaces, and the digest is what says so.
builder_from_kin() {
  [ "${MEDAKA_BUILDER_KIN:-1}" != "0" ] || return 1
  _fk="$(builder_kin "$ROOT" "$BUILDER_GENERATION" "$FP_CODEGEN")" || return 1
  [ -n "$_fk" ] || return 1
  _fk_from="$_fk/.medaka"
  rm -rf "$BUILDER_DIR"/kin.[0-9]*
  _fk_tmp="$BUILDER_DIR/kin.$$"
  mkdir -p "$_fk_tmp/pair" "$PKG_KEEP_DIR" || return 1
  _fk_ok=0
  _fk_c="$(cat "$_fk_from/builder/codegen.srcstamp" 2>/dev/null)"
  _fk_g="$(cat "$_fk_from/builder/generation" 2>/dev/null)"
  _fk_b="$(cat "$_fk_from/builder/backend.srcstamp" 2>/dev/null)"
  _fk_src="$(cat "$_fk_from/builder/sources" 2>/dev/null)"
  _fk_k1="$(cat "$_fk_from/package/key" "$_fk_from/package/runtime" 2>/dev/null)"
  _fk_basis="$(builder_kin_basis "$ROOT" "$(git -C "$ROOT" rev-parse --verify -q HEAD 2>/dev/null)" \
    "$(git -C "$_fk" rev-parse --verify -q HEAD 2>/dev/null)")" || _fk_basis=""
  if [ -n "$_fk_basis" ] && [ "$_fk_c" = "$FP_CODEGEN" ] && [ "$_fk_g" = "$BUILDER_GENERATION" ] && [ -n "$_fk_b" ] \
     && cp "$_fk_from/builder/medaka_emitter" "$_fk_tmp/medaka_emitter" 2>/dev/null \
     && cp "$_fk_from/package/package.o" "$_fk_tmp/package.o" 2>/dev/null \
     && [ "$(cat "$_fk_from/builder/codegen.srcstamp" 2>/dev/null)" = "$_fk_c" ] \
     && [ "$(cat "$_fk_from/builder/generation" 2>/dev/null)" = "$_fk_g" ] \
     && [ "$(cat "$_fk_from/builder/backend.srcstamp" 2>/dev/null)" = "$_fk_b" ] \
     && [ "$(cat "$_fk_from/builder/sources" 2>/dev/null)" = "$_fk_src" ] \
     && [ -s "$_fk_tmp/package.o" ] && grep -q MEDAKA_EMITTER_MODE "$_fk_tmp/medaka_emitter" 2>/dev/null; then
    _fk_main=0
    _fk_digest="$(builder_digest "$_fk_tmp/medaka_emitter")"
    [ -z "$_fk_digest" ] || [ "$_fk_src" != "main $_fk_digest" ] || _fk_main=1
    case "$_fk_basis" in
      *" main") _fk_may="$_fk_main" ;;
      *) _fk_may=1 ;;
    esac
    cp "$_fk_from/base-record"/base-*.rec "$_fk_from/base-record"/base-*.ll "$_fk_tmp/pair/" 2>/dev/null || rm -f "$_fk_tmp/pair"/base-*
    if [ "$_fk_may" = 1 ] \
       && rm -f "$BUILDER_STAMP" "$BUILDER_BACKEND_STAMP" "$BUILDER_GENERATION_STAMP" "$BUILDER_SOURCES_STAMP" \
            "$BUILDER_UNTRIED" "$PKG_KEEP_DIR/key" "$PKG_KEEP_RUNTIME" \
       && mv "$_fk_tmp/package.o" "$PKG_KEEP_DIR/package.o" \
       && chmod +x "$_fk_tmp/medaka_emitter" && mv "$_fk_tmp/medaka_emitter" "$BUILDER"; then
      # The key says what the package was emitted from, so it is kept only when it
      # was the same before and after the object was copied.
      if [ -n "$_fk_k1" ] && [ "$(cat "$_fk_from/package/key" "$_fk_from/package/runtime" 2>/dev/null)" = "$_fk_k1" ]; then
        cp "$_fk_from/package/key" "$PKG_KEEP_DIR/key" 2>/dev/null \
          && cp "$_fk_from/package/runtime" "$PKG_KEEP_RUNTIME" 2>/dev/null \
          && [ "$(cat "$PKG_KEEP_DIR/key" "$PKG_KEEP_RUNTIME" 2>/dev/null)" = "$_fk_k1" ] \
          || rm -f "$PKG_KEEP_DIR/key" "$PKG_KEEP_RUNTIME"
      fi
      if ls "$_fk_tmp/pair"/base-*.rec >/dev/null 2>&1; then
        rm -rf "$BASE_RECORD_DIR"
        mv "$_fk_tmp/pair" "$BASE_RECORD_DIR" 2>/dev/null || true
      fi
      [ "$_fk_main" != 1 ] || printf 'main %s\n' "$_fk_digest" > "$BUILDER_SOURCES_STAMP"
      printf '%s\n' "$_fk_b" > "$BUILDER_BACKEND_STAMP" \
        && printf '%s\n' "$BUILDER_GENERATION" > "$BUILDER_GENERATION_STAMP" \
        && printf '%s\n' "$FP_CODEGEN" > "$BUILDER_STAMP" && _fk_ok=1
    fi
  fi
  rm -rf "$_fk_tmp"
  [ "$_fk_ok" = 1 ]
}

# builder_main_stamp: say that $BUILDER is of sources the merge queue tested, in a
# stamp that holds its digest and so speaks of no other binary.
builder_main_stamp() {
  _ms="$(builder_digest "$BUILDER")"
  rm -f "$BUILDER_SOURCES_STAMP"
  [ -z "$_ms" ] || printf 'main %s\n' "$_ms" > "$BUILDER_SOURCES_STAMP"
}

# A tree with no builder for its code generator takes the box's (see BUILDER_KEY).
# Not when two stages were asked for, and not in CI, which keeps no builder.
if [ "$MEDAKA_TWO_STAGE" != "1" ] && [ "$FORCE_EMITTER_REBUILD" != "1" ] && [ -z "${CI:-}" ] \
   && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] && [ -n "$PCG_BIN" ] \
   && { [ "$BUILDER_SAME_PASSES" != "1" ] || [ "$BUILDER_OLD" = "1" ]; } \
   && [ -n "$CACHE_DIR" ] && [ -f "$CACHE_DIR/$BUILDER_KEY.bin" ]; then
  if builder_take "$BUILDER_KEY" "$FP_CODEGEN"; then
    BUILDER_SAME_PASSES=1
    BUILDER_OLD=0
    echo "builder: taken from the build cache ($BUILDER_KEY), a medaka built from a tested commit of main with this tree's code generator."
    build_said "the builder came from the cache"
  fi
fi
# ...and when the box has none, the one of a worktree on the same line of work.
if [ "$MEDAKA_TWO_STAGE" != "1" ] && [ "$FORCE_EMITTER_REBUILD" != "1" ] && [ -z "${CI:-}" ] \
   && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] && [ -n "$PCG_BIN" ] \
   && { [ "$BUILDER_SAME_PASSES" != "1" ] || [ "$BUILDER_OLD" = "1" ]; }; then
  if builder_from_kin; then
    BUILDER_SAME_PASSES=1
    BUILDER_OLD=0
    BUILDER_FROM_KIN=1
    echo "builder: taken from the worktree $_fk, which is on this tree's line of work and whose builder has this tree's code generator."
    build_said "the builder came from a worktree"
  fi
fi

# ...and when no tree hands one either, a tree with no builder at all takes the
# stored builder the box used last, which has another code generator: the commit of
# main it was built from is, as a rule, a few merges from this tree's. Two stages
# would start from this same binary (see the cold start). To this build it is a
# builder with an earlier code generator (see THE CODE GENERATOR IN ONE STAGE): one
# stage stands when it and the binary it links print the same stdlib package, and
# the build starts again with two when they do not, or when it refuses the tree or
# what it printed does not link (see BUILDER_UNTRIED).
#
# Not a tree whose sources are main's. Its two stages are what stores the builder of
# this code generator, the record of its emission and its ./medaka for every tree
# after it (builder_put), and a one-stage binary of another code generator's builder
# is none of the three.
BUILDER_FROM_STORE=0
if [ "$MEDAKA_TWO_STAGE" != "1" ] && [ "$FORCE_EMITTER_REBUILD" != "1" ] && [ -z "${CI:-}" ] \
   && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] && [ -n "$PCG_BIN" ] \
   && [ ! -x "$BUILDER" ] && [ "$SOURCES_ON_MAIN" != "1" ]; then
  if builder_take_last; then
    echo "builder: taken from the build cache ($LAST_BUILDER_KEY), a medaka built from a tested commit of main with another code generator than this tree's."
    build_said "the builder came from the cache, of another code generator"
  fi
fi
# Also the one an earlier build took and did not get to the end with: its ./medaka
# came from the cache, or it was stopped.
if [ -x "$BUILDER" ] && [ -f "$BUILDER_UNTRIED" ]; then BUILDER_FROM_STORE=1; fi

# One stage or two (see ONE STAGE). Decided here, ahead of the cold start, which a
# one-stage build has no use for: it never runs $EMITTER to compile.
ONE_STAGE=0
if [ "$MEDAKA_TWO_STAGE" != "1" ] && [ "$FORCE_EMITTER_REBUILD" != "1" ] \
   && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] && [ -n "$PCG_BIN" ] \
   && [ -s "$PKG_KEEP_DIR/package.o" ] && [ -x "$BUILDER" ]; then
  if [ "$BUILDER_OLD" = "1" ]; then
    echo "builder: the kept builder is of generation $BUILDER_KEPT_GENERATION and this tree's builds want $BUILDER_GENERATION, so this build takes two stages and leaves a new one."
    build_said "two stages: the kept builder is of generation $BUILDER_KEPT_GENERATION"
  else
    ONE_STAGE=1
  fi
elif [ "$BUILD_AGAIN" = "1" ]; then :
elif [ "$MEDAKA_TWO_STAGE" = "1" ] || [ "$FORCE_EMITTER_REBUILD" = "1" ]; then build_said "two stages: asked for"
elif [ ! -x "$BUILDER" ]; then build_said "two stages: no builder"
elif [ ! -s "$PKG_KEEP_DIR/package.o" ]; then build_said "two stages: no kept package"
elif [ "$CLI_STAMP_APPLIES" != "1" ]; then build_said "two stages: the output is not ./medaka"
elif [ -n "${MEDAKA_LINK_ENTRY:-}" ]; then build_said "two stages: another entry is linked"
else build_said "two stages: no one-stage link for this build"
fi
[ "$ONE_STAGE" = "1" ] || cold_start

# ---- Resolve section-level dead-code-elim flags (issue #120) --------------------
# -ffunction-sections/-fdata-sections put each fn/global in its own section so the
# LINKER's real relocation graph (not source-level analysis) decides what's
# reachable: source DCE (compiler/ir/dce.mdk) cannot prune an impl (dict-passing
# means pruning one could be a silent miscompile), but the linker sees the actual
# call/dict relocations and recovers exactly what source DCE is obliged to leave
# behind (measured 77% smaller binary on a sample fixture). The matching LINKER
# flag differs: GNU ld/gold/lld (Linux) take --gc-sections; macOS's ld64 has no
# such flag and uses -dead_strip instead — dual-platform per AGENTS.md.
GC_SECTION_CFLAGS="-ffunction-sections -fdata-sections"
case "$(uname -s)" in
  Darwin) GC_SECTION_LDFLAGS="-Wl,-dead_strip" ;;
  *) GC_SECTION_LDFLAGS="-Wl,--gc-sections" ;;
esac

# ---- ThinLTO link flags (see PARALLEL CODEGEN above) ---------------------------
# The ThinLTO backend writes one object per imported-summary group and can reuse
# them across links. Its keys are computed over each module's IDENTIFIER, which is
# the path clang was handed — so this cache only ever hits because pcg_link runs
# the partition compiles from inside the partition directory under RELATIVE names
# (issue #2752). What an EDIT then costs depends on how many partitions import the
# changed one — see the granularity paragraph under "PARALLEL CODEGEN".
# It lives under $MEDAKA_SCRATCH for the same reason the build cache does:
# /tmp on the dev box is a RAM-backed tmpfs, and a cache that evaporates under
# memory pressure is not a cache. `mkdir -p` failure is ignored — an unwritable
# cache directory makes the link cold, never broken.
#
# `-fuse-ld` is given lld's ABSOLUTE path: on this box ld.lld is not on PATH (only
# /usr/bin/clang is), and clang accepts an absolute path here where a bare `lld`
# would not resolve. macOS instead links through Apple's `ld`, which understands
# `-flto=thin` but has neither --thinlto-jobs nor --thinlto-cache-dir; its cache
# knob is -cache_path_lto and its backend parallelism is not ours to set. UNTESTED
# on macOS — no Darwin box was available; the flags are written from ld64's
# documented spelling, not from a measurement.
PCG_CACHE_DIR="$MEDAKA_SCRATCH/medaka-thinlto-cache"
PCG_OBJECT_CACHE_DIR="$MEDAKA_SCRATCH/medaka-partition-cache"
# Objects kept. A cold build of the emitter and the CLI writes about 2,250 (90 MB),
# and every worktree that shares $MEDAKA_SCRATCH shares the directory. At 65,536
# objects it holds about 5 GB.
PCG_OBJECT_CACHE_MAX="${MEDAKA_PARTITION_CACHE_MAX:-65536}"
case "$PCG_OBJECT_CACHE_MAX" in
  ''|*[!0-9]*) echo "MEDAKA_PARTITION_CACHE_MAX must be a non-negative integer" >&2; exit 1 ;;
esac
if [ "$HASH_KIND" = cksum ] || [ "$PCG_OBJECT_CACHE_MAX" = 0 ] || [ "${MEDAKA_PARTITION_CACHE:-1}" = 0 ]; then
  PCG_OBJECT_CACHE_DIR=
fi
PCG_TARGET=
if [ -n "$PCG_OBJECT_CACHE_DIR" ]; then
  PCG_TARGET="$("$CC" -dumpmachine 2>/dev/null)" || PCG_TARGET=
  [ -n "$PCG_TARGET" ] || PCG_OBJECT_CACHE_DIR=
fi
if [ -n "$PCG_OBJECT_CACHE_DIR" ]; then
  mkdir -p "$PCG_OBJECT_CACHE_DIR" 2>/dev/null || PCG_OBJECT_CACHE_DIR=
fi
PCG_LTO_LDFLAGS=""
if [ -n "$PCG_BIN" ]; then
  mkdir -p "$PCG_CACHE_DIR" 2>/dev/null || true
  case "$(uname -s)" in
    Darwin) PCG_LTO_LDFLAGS="-Wl,-cache_path_lto,$PCG_CACHE_DIR" ;;
    *) PCG_LTO_LDFLAGS="-fuse-ld=$PCG_BIN/ld.lld -Wl,--thinlto-jobs=$MEDAKA_CODEGEN_JOBS -Wl,--thinlto-cache-dir=$PCG_CACHE_DIR" ;;
  esac
  [ "$PCG_IMPORT" = hot ] && PCG_LTO_LDFLAGS="$PCG_LTO_LDFLAGS -Wl,-mllvm,-import-instr-limit=0 -DMDK_LTO_IMPORT_HOT"
fi

# pcg_partition() now lives in test/lib/pcg_partition.sh (sourced near the top
# of this script), so test/diff_compiler_partition_stability.sh can exercise
# the exact awk this script runs without running a build (#2780). See that
# file for the full contract comment.

# ---- pcg_link: the ThinLTO half of PARALLEL CODEGEN (issues #2681, #2725, #2752) -
#
#   pcg_link <in.ll> <out-binary> <-O level> <errfile> [extra clang args ...]
#
# Partition the module by source module, compile each partition to ThinLTO bitcode
# concurrently, then let clang drive one ThinLTO link. The C runtime joins that
# link as thin bitcode too (rt_objects), while the trailing args are objects that
# stay plain ones: stage B passes its provenance object that way, which is the
# point of it (see stage B).
#
# Returns nonzero on any failure with the reason appended to <errfile>; both call
# sites treat that exactly as they treat a clang failure, so a partition that
# cannot be split or compiled is a hard build failure, never a silent fallback to a
# binary built some other way.
#
# 🚨 THE PARTITION COMPILES AND THE LINK RUN WITH $_pdir AS THE WORKING DIRECTORY
# and name the partitions relatively. clang stamps the input path into the module
# identifier it writes into the bitcode, and lld keys the ThinLTO cache on that
# identifier — so an absolute name under a per-build `mktemp -d` gives every module
# a unique key and the cache the link is handed can never hit. Measured before this
# was fixed: two identical forced builds wrote 34 fresh entries and reused none.
# The caller's paths are absolutized here because that cd invalidates a relative one.
#
# 🚨 The partition files are EXTENSIONLESS, and `clang -c` on one fails instantly
# with "unknown file type" unless it is told `-x ir`. Inside the `&` fan-out below
# that failure would be silent and the whole "build" would finish in seconds with no
# objects at all — which is why every partition's status file is checked for `ok`
# AND its .o is checked for existence before the link.
#
# $GC_SECTION_CFLAGS is passed to the partition compiles as well as the link:
# without per-function/-data sections in the emitted objects, $GC_SECTION_LDFLAGS
# has nothing per-symbol to strip and the section-level DCE of issue #120 quietly
# stops working.
# A failed hash must never produce a cache key or validate an object.
pcg_digest() {
  _pcg_digest_output="$(hash_stream)" || return 1
  _pcg_digest_value="${_pcg_digest_output%% *}"
  case "$_pcg_digest_value" in *[!0-9a-f]*|'') return 1 ;; esac
  [ "${#_pcg_digest_value}" = 64 ] || return 1
  printf '%s\n' "$_pcg_digest_value"
}

# Each partition's bitcode carries its input name, so both the name and the
# complete IR belong in the key. Validate the copied object, not the shared
# cache file: another build may replace or evict a cache entry concurrently.
#
# A fourth argument replaces the `-flto=thin` the partitions are compiled with, so
# the stdlib package, which links as a native object beside the ThinLTO modules,
# shares the cache and its validation. It is an empty word for a plain object.
# PCG_LAST says whether the last call was served from the cache or compiled.
# The text a partition's cache key is the digest of: $1 the digest of its IR, the
# rest clang's arguments for it.
pcg_key_text() {
  printf '%s\n' 'partition-bitcode-v1' "$FP_TOOLCHAIN" "$CC" "$PCG_TARGET" "${MACOSX_DEPLOYMENT_TARGET:-}" "${SDKROOT:-}" "${CCC_OVERRIDE_OPTIONS:-}" "$@"
}
pcg_cached_compile() {
  _pcg_input="$1"; _pcg_opt="$2"; _pcg_err="$3"; _pcg_lto="${4--flto=thin}"
  _pcg_obj="$_pcg_input.o"
  PCG_LAST=compiled
  set -- -x ir "$_pcg_opt" $_pcg_lto -c $GC_SECTION_CFLAGS "$_pcg_input" -o "$_pcg_obj"
  _pcg_key=
  if [ -n "$PCG_OBJECT_CACHE_DIR" ] \
     && _pcg_input_digest="$(pcg_digest < "$_pcg_input")" \
     && _pcg_key="$(pcg_key_text "$_pcg_input_digest" "$@" | pcg_digest)"; then
    _pcg_cached="$PCG_OBJECT_CACHE_DIR/$_pcg_key.o"
    _pcg_sum="$PCG_OBJECT_CACHE_DIR/$_pcg_key.sha"
    if [ -f "$_pcg_cached" ] && [ -f "$_pcg_sum" ] \
       && _pcg_expected="$(cat "$_pcg_sum" 2>/dev/null)" \
       && cp "$_pcg_cached" "$_pcg_obj" 2>/dev/null \
       && [ -s "$_pcg_obj" ] \
       && _pcg_actual="$(pcg_digest < "$_pcg_obj")" \
       && [ "$_pcg_actual" = "$_pcg_expected" ]; then
      touch "$_pcg_cached" 2>/dev/null || true
      : > "$_pcg_err"
      PCG_LAST=hit
      return 0
    fi
    rm -f "$_pcg_obj"
  fi
  if ! "$CC" "$@" 2>"$_pcg_err"; then
    rm -f "$_pcg_obj"
    return 1
  fi
  [ -s "$_pcg_obj" ] || return 1
  if [ -n "$_pcg_key" ]; then
    _pcg_tmp="$(mktemp "$PCG_OBJECT_CACHE_DIR/.pcg.XXXXXXXXXX" 2>/dev/null)" || _pcg_tmp=
    if [ -n "$_pcg_tmp" ] && cp "$_pcg_obj" "$_pcg_tmp.o" 2>/dev/null \
       && pcg_digest < "$_pcg_tmp.o" > "$_pcg_tmp.sha" \
       && [ -s "$_pcg_tmp.sha" ]; then
      mv -f "$_pcg_tmp.o" "$_pcg_cached" 2>/dev/null \
        && mv -f "$_pcg_tmp.sha" "$_pcg_sum" 2>/dev/null || true
    fi
    if [ -n "$_pcg_tmp" ]; then
      rm -f "$_pcg_tmp" "$_pcg_tmp.o" "$_pcg_tmp.sha" 2>/dev/null || true
    fi
  fi
  return 0
}

# Least recently used first: a hit touches its object. Sorting the directory costs
# time proportional to its size and every build ends here, so the sort waits until
# the count is an eighth over the cap, and then trims back to the cap.
#
# Counting costs time proportional to its size too (0.4 s of every build at 70,000
# objects), so the directory is looked at once an hour: .counted is when. The cache
# can then pass the cap by what an hour's builds add, until the next look trims it.
pcg_evict_objects() {
  [ -n "$PCG_OBJECT_CACHE_DIR" ] || return 0
  [ -z "$(find "$PCG_OBJECT_CACHE_DIR/.counted" -mmin -60 2>/dev/null)" ] || return 0
  : > "$PCG_OBJECT_CACHE_DIR/.counted" 2>/dev/null || return 0
  find "$PCG_OBJECT_CACHE_DIR" -name '.pcg.*' -type f -mtime +1 -delete 2>/dev/null || true
  _pcg_count="$(ls -f "$PCG_OBJECT_CACHE_DIR" 2>/dev/null | grep -c '\.o$')"
  [ "$_pcg_count" -gt $(( PCG_OBJECT_CACHE_MAX + PCG_OBJECT_CACHE_MAX / 8 )) ] || return 0
  ( cd "$PCG_OBJECT_CACHE_DIR" || exit 0
    ls -1t | awk -v max="$PCG_OBJECT_CACHE_MAX" '
      /\.o$/ && ++n > max { print; sub(/o$/, "sha"); print }' | xargs rm -f ) 2>/dev/null || true
}

# Digests of the files named on stdin, one `<digest>  <name>` line each, from as few
# hasher processes as their names fit in.
pcg_hash_files() {
  case "$HASH_KIND" in
    sha256sum) xargs sha256sum ;;
    shasum) xargs shasum -a 256 ;;
    *) return 1 ;;
  esac
}

# pcg_fetch_hits OPT: in a directory of partitions listed in ./names, copy in every
# object the partition cache holds and write the names it does not hold to ./misses.
# It answers what pcg_cached_compile would for each, with a constant number of
# processes where that takes a dozen a partition: a build that changed one module
# was spending more time finding its 1,500 other objects than compiling. Whatever it
# cannot settle it leaves in ./misses, and pcg_cached_compile settles those.
pcg_fetch_hits() {
  _pf_opt="$1"
  : > fetch; : > expect; : > hits
  cp names misses || return 1
  [ -n "$PCG_OBJECT_CACHE_DIR" ] || return 0
  # xargs splits its input at blanks and quotes.
  case "$PCG_OBJECT_CACHE_DIR" in *[!A-Za-z0-9_./+,:@=-]*) return 0 ;; esac
  pcg_hash_files < names > in.sums 2>/dev/null || return 0
  mkdir keys || return 0
  while read -r _pf_digest _pf_name; do
    case "$_pf_digest" in *[!0-9a-f]*|'') return 0 ;; esac
    [ "${#_pf_digest}" = 64 ] || return 0
    pcg_key_text "$_pf_digest" -x ir "$_pf_opt" -flto=thin -c $GC_SECTION_CFLAGS "$_pf_name" -o "$_pf_name.o" > "keys/$_pf_name"
  done < in.sums
  ( cd keys && pcg_hash_files < ../names ) > key.sums 2>/dev/null || return 0
  : > misses
  while read -r _pf_key _pf_name; do
    _pf_cached="$PCG_OBJECT_CACHE_DIR/$_pf_key.o"
    _pf_expected=
    if [ "${#_pf_key}" = 64 ] && [ -f "$_pf_cached" ] && [ -f "$PCG_OBJECT_CACHE_DIR/$_pf_key.sha" ] \
       && read -r _pf_expected < "$PCG_OBJECT_CACHE_DIR/$_pf_key.sha" && [ "${#_pf_expected}" = 64 ]; then
      printf '%s\n%s\n' "$_pf_cached" "$_pf_name.o" >> fetch
      printf '%s  %s\n' "$_pf_expected" "$_pf_name.o" >> expect
    else
      printf '%s\n' "$_pf_name" >> misses
    fi
  done < key.sums
  [ -s fetch ] || return 0
  xargs -n 2 -P "$MEDAKA_CODEGEN_JOBS" cp < fetch 2>/dev/null
  # An object that is not the one stored (or did not arrive) is compiled instead.
  sed 's/^[0-9a-f]*  //' expect | pcg_hash_files > got.sums 2>/dev/null
  awk 'NR == FNR { got[$2] = $1; next }
       { name = substr($2, 1, length($2) - 2)
         if (got[$2] == $1) print name > "hits"; else print name >> "misses" }' got.sums expect
  while read -r _pf_name; do rm -f "$_pf_name.o"; done < misses
  # A hit is the newest entry of the cache, as pcg_cached_compile leaves one.
  awk 'NR % 2 == 1' fetch | xargs touch 2>/dev/null || true
}

# ---- THE C RUNTIME, COMPILED ONCE -----------------------------------------------
#
# A ThinLTO link that is handed the runtime's C sources compiles them itself, one
# after another, in every link: 3.5 s of a 6 s link of the compiler (2026-12-23).
# rt_objects compiles each source to thin bitcode instead, several at once, and
# keeps the objects beside the partitions' (pcg_cached_compile), so a link whose
# runtime another link has compiled takes them as they are. The sources stay in the
# LTO unit: a link is given the bitcode it used to make.
#
#   rt_objects <-O level> <runtime dir> <errfile>
#
# Run in a link's working directory, with the runtime named as the link names it
# (./runtime-src, see pcg_link): bitcode carries its source's name. It leaves
# ./rtobjs, the objects one a line in the order the sources are linked.
#
# An object is a function of its source, the headers it includes and clang's
# arguments. The key takes the first two as $FP_RUNTIME, the digest of every
# runtime source, and the include path of the collector with this tree's root
# taken out of it, so trees with the same runtime share objects. An object is kept
# only when no runtime source moved since that digest was taken.
#
# Under the `hot` import policy medaka_rt.c gives two objects (see CROSS-PARTITION
# IMPORTING): the functions generated code inlines (-DMDK_HOT_ONLY), whose bitcode
# is the same after an edit anywhere else in the runtime, and the rest
# (-DMDK_HOT_ELSEWHERE).
rt_objects() {
  _ro_opt="$1"; _ro_rtd="$2"; _ro_err="$3"
  _ro_hot=
  [ "$PCG_IMPORT" = hot ] && _ro_hot="-DMDK_LTO_IMPORT_HOT"
  mkdir -p rt || return 1
  : > rtobjs; : > rttodo
  _ro_inc="$(printf '%s' "$GC_CFLAGS" | sed "s|$ROOT|<root>|g")"
  _ro_n=0
  # One source a line, then what its compile defines beside $_ro_hot ("-": nothing).
  : > rtsrcs
  if [ -n "$_ro_hot" ]; then
    printf '%s\n%s\n' "$_ro_rtd/medaka_rt.c" -DMDK_HOT_ONLY "$_ro_rtd/medaka_rt.c" -DMDK_HOT_ELSEWHERE >> rtsrcs
  else
    printf '%s\n%s\n' "$_ro_rtd/medaka_rt.c" - >> rtsrcs
  fi
  for _ro_src in "$_ro_rtd"/vm/*.c "$_ro_rtd/medaka_process.c" "$_ro_rtd/medaka_stdio.c"; do
    printf '%s\n%s\n' "$_ro_src" - >> rtsrcs
  done
  while IFS= read -r _ro_src && IFS= read -r _ro_def; do
    [ "$_ro_def" != - ] || _ro_def=
    _ro_obj="rt/$_ro_n.o"
    _ro_n=$(( _ro_n + 1 ))
    printf '%s\n' "$_ro_obj" >> rtobjs
    _ro_key=
    if [ -n "$PCG_OBJECT_CACHE_DIR" ]; then
      _ro_key="$(pcg_key_text runtime-bitcode-v1 "$FP_RUNTIME" "$_ro_inc" -pthread "$_ro_opt" -flto=thin $_ro_hot $_ro_def $GC_SECTION_CFLAGS -c "$_ro_src" | pcg_digest)" || _ro_key=
    fi
    if [ -n "$_ro_key" ] \
       && [ -f "$PCG_OBJECT_CACHE_DIR/$_ro_key.o" ] && [ -f "$PCG_OBJECT_CACHE_DIR/$_ro_key.sha" ] \
       && cp "$PCG_OBJECT_CACHE_DIR/$_ro_key.o" "$_ro_obj" 2>/dev/null && [ -s "$_ro_obj" ] \
       && [ "$(pcg_digest < "$_ro_obj")" = "$(cat "$PCG_OBJECT_CACHE_DIR/$_ro_key.sha" 2>/dev/null)" ]; then
      touch "$PCG_OBJECT_CACHE_DIR/$_ro_key.o" 2>/dev/null || true
      continue
    fi
    rm -f "$_ro_obj"
    printf '%s\n%s\n%s\n%s\n' "$_ro_src" "$_ro_obj" "${_ro_key:--}" "${_ro_def:--}" >> rttodo
  done < rtsrcs
  [ -s rttodo ] || return 0
  # A pool of $MEDAKA_CODEGEN_JOBS workers, as the partitions are compiled.
  _ro_j=0
  while [ "$_ro_j" -lt "$MEDAKA_CODEGEN_JOBS" ]; do
    (
      _ro_k=0
      while IFS= read -r _ro_src && IFS= read -r _ro_obj && IFS= read -r _ro_key && IFS= read -r _ro_def; do
        if [ $(( _ro_k % MEDAKA_CODEGEN_JOBS )) = "$_ro_j" ]; then
          [ "$_ro_def" != - ] || _ro_def=
          # $_ro_hot, $_ro_def and the GC flag vars are deliberately unquoted word lists.
          "$CC" -pthread "$_ro_opt" -flto=thin $_ro_hot $_ro_def $GC_SECTION_CFLAGS $GC_CFLAGS -c "$_ro_src" -o "$_ro_obj" 2>"rt/err.$_ro_k" \
            && [ -s "$_ro_obj" ] || : > "rt/failed.$_ro_k"
        fi
        _ro_k=$(( _ro_k + 1 ))
      done < rttodo
    ) &
    _ro_j=$(( _ro_j + 1 ))
  done
  wait
  for _ro_f in rt/failed.*; do
    [ -e "$_ro_f" ] || continue
    echo "runtime: a C source produced no ThinLTO object:" >>"$_ro_err"
    cat "rt/err.${_ro_f#rt/failed.}" >>"$_ro_err" 2>/dev/null
    return 1
  done
  # What was compiled was read after $FP_RUNTIME was taken.
  [ -n "$PCG_OBJECT_CACHE_DIR" ] && ! runtime_moved || return 0
  while IFS= read -r _ro_src && IFS= read -r _ro_obj && IFS= read -r _ro_key && IFS= read -r _ro_def; do
    [ "$_ro_key" != - ] || continue
    _ro_tmp="$(mktemp "$PCG_OBJECT_CACHE_DIR/.pcg.XXXXXXXXXX" 2>/dev/null)" || continue
    if cp "$_ro_obj" "$_ro_tmp.o" 2>/dev/null && pcg_digest < "$_ro_tmp.o" > "$_ro_tmp.sha" && [ -s "$_ro_tmp.sha" ]; then
      mv -f "$_ro_tmp.o" "$PCG_OBJECT_CACHE_DIR/$_ro_key.o" 2>/dev/null \
        && mv -f "$_ro_tmp.sha" "$PCG_OBJECT_CACHE_DIR/$_ro_key.sha" 2>/dev/null || true
    fi
    rm -f "$_ro_tmp" "$_ro_tmp.o" "$_ro_tmp.sha" 2>/dev/null || true
  done < rttodo
  return 0
}

pcg_link() {
  _ll="$1"; _pout="$2"; _popt="$3"; _perr="$4"
  shift 4
  case "$_ll"   in /*) ;; *) _ll="$PWD/$_ll" ;; esac
  case "$_pout" in /*) ;; *) _pout="$PWD/$_pout" ;; esac
  case "$_perr" in /*) ;; *) _perr="$PWD/$_perr" ;; esac
  _pdir="$WORK/pcg.$$"
  rm -rf "$_pdir"
  mkdir -p "$_pdir" || { echo "pcg: cannot create $_pdir" >>"$_perr"; return 1; }

  # PCG_PARTS_USED and PCG_MODE_USED are what this input actually got: both are
  # per-input (the count under the derived default, the scheme when marker-less IR
  # degrades), so the caller's log line and its cache key read them from here rather
  # than from $MEDAKA_CODEGEN_PARTS and $PCG_MODE, which are decided before any IR
  # exists.
  _pcg_t0="$(date +%s)"
  _pinfo="$(pcg_partition "$_ll" "$_pdir" "$MEDAKA_CODEGEN_PARTS" named 2>>"$_perr")"
  _pcg_t1="$(date +%s)"
  PCG_PARTS_USED="${_pinfo% *}"
  case "$PCG_PARTS_USED" in
    ''|*[!0-9]*) echo "pcg: module partitioning failed" >>"$_perr"; return 1 ;;
  esac
  if [ "${_pinfo#* }" = "nomark" ]; then
    PCG_MODE_USED="thinlto-nomark-1"
  else
    PCG_MODE_USED="$PCG_MODE"
  fi

  (
    cd "$_pdir" || exit 1

    # $MEDAKA_CODEGEN_JOBS workers, each taking every JOBSth partition. A worker
    # POOL and not one job per partition: there are as many partitions as modules
    # now, and 73 concurrent -O2 clangs on a 12-core box is not a build, it is a
    # thrash. Striding rather than waves of $JOBS means the one 200k-line partition
    # never barriers the rest behind it.
    # Each compile gets its OWN status and error file: POSIX `wait` reports only the
    # last job's exit status, so a mid-list failure is otherwise invisible, and
    # concurrent appends to one shared error file interleave. A missing status file
    # counts as a failure, not as success.
    # Each partition is compiled under the name pcg_partition gave it, which for a
    # module is a hash of its scope: the bitcode carries the input's name, so under
    # p<i> adding one module would move every later partition off its cache entry.
    # n<i> holds partition i's name; a missing or short list keeps the ordinals.
    # ./names lists the partitions as the partitioner named their files; an IR
    # without markers is the one file p0.
    if [ "$(wc -l < names 2>/dev/null | tr -d ' ')" != "$PCG_PARTS_USED" ]; then
      _i=0
      : > names
      while [ "$_i" -lt "$PCG_PARTS_USED" ]; do
        printf 'p%s\n' "$_i" >> names
        _i=$(( _i + 1 ))
      done
    fi

    pcg_fetch_hits "$_popt" || cp names misses || exit 1

    _j=0
    while [ "$_j" -lt "$MEDAKA_CODEGEN_JOBS" ]; do
      (
        _k=0
        while IFS= read -r _pcg_part; do
          if [ $(( _k % MEDAKA_CODEGEN_JOBS )) = "$_j" ]; then
            if pcg_cached_compile "$_pcg_part" "$_popt" "$_pcg_part.err"
            then : > "$_pcg_part.$PCG_LAST"
            else rm -f "$_pcg_part.o"
            fi
          fi
          _k=$(( _k + 1 ))
        done < misses
      ) &
      _j=$(( _j + 1 ))
    done
    wait

    _objs=""
    _i=0
    while IFS= read -r _pcg_part; do
      if [ ! -s "$_pcg_part.o" ]; then
        echo "pcg: partition $_i ($_pcg_part) produced no ThinLTO object:" >>"$_perr"
        cat "$_pcg_part.err" >>"$_perr" 2>/dev/null
        exit 1
      fi
      _objs="$_objs $_pcg_part.o"
      _i=$(( _i + 1 ))
    done < names

    _pcg_t2="$(date +%s)"
    _pcg_hits=$(( $(wc -l < hits | tr -d ' ') + $(ls | grep -c '\.hit$') ))
    # The C runtime is thin bitcode in this link, and bitcode carries the name its
    # source was given. A partition that imports from the runtime is keyed in the
    # link cache by the runtime's bytes, so under an absolute path no two trees share
    # an entry: the link of a new worktree ran 40 s with every partition cached,
    # where a second link in one tree runs 5 (2026-12-22). Named through a link in
    # this directory, the bytes are the same in every tree.
    _rtd="$ROOT/runtime"
    rm -f runtime-src
    ln -s "$ROOT/runtime" runtime-src 2>/dev/null && [ -f runtime-src/medaka_rt.c ] && _rtd=runtime-src
    rt_objects "$_popt" "$_rtd" "$_perr" || exit 1
    # $_objs, $PCG_LTO_LDFLAGS and the GC flag vars are deliberately unquoted word lists.
    "$CC" -pthread "$_popt" -flto=thin $PCG_LTO_LDFLAGS "$@" $GC_SECTION_CFLAGS $GC_CFLAGS \
          $_objs @rtobjs $GC_LIBS "$GC_SECTION_LDFLAGS" -lm -o "$_pout" 2>>"$_perr"
    _pcg_rc=$?
    echo "  codegen: partition $(( _pcg_t1 - _pcg_t0 ))s; compile $(( _pcg_t2 - _pcg_t1 ))s ($_pcg_hits of $PCG_PARTS_USED partitions from the partition cache); ThinLTO link $(( $(date +%s) - _pcg_t2 ))s."
    exit "$_pcg_rc"
  )
}

# ---- UNITS: one LLVM module a source module, lowered only when its key is new ----
#
# UNITS: the builder is asked for the CLI a unit at a time
# (compiler/tools/emit_units.mdk), and its module store serves a module whose
# imports hand on what they did when it was checked (MEDAKA_STORE_CUTOFF,
# compiler/driver/module_store.mdk). A build outside CI does both unless
# MEDAKA_BUILD_UNITS=0 or MEDAKA_STORE_CUTOFF=0 says otherwise; CI, which keeps
# no store between runs and links what is released, does neither unless
# MEDAKA_BUILD_UNITS=1 asks. After an edit to one module the build then lowers
# and compiles that module's unit and the units that read what it changed, where
# a whole-program build lowers every module again. The ./medaka it links runs
# the same passes and prints the same IR for the compiler; LLVM inlines nothing
# across its units, which costs it about half a percent in instructions
# (archive/perf/2026-12-23-unit-built-compiler-speed.*).
#
# The builder prints the entry unit, writes every
# other unit under the key of what it was lowered from into the store
# MEDAKA_UNIT_STORE names, lowering only the units whose key the store does not
# hold, and lists every unit's IR file in $UNIT_DIR/manifest. A builder that
# predates units prints the whole program and writes no manifest, and the build
# goes on as it would without the switch.
#
# A two-stage build asks its own emitter the same, and tells it which compiler it
# is (MEDAKA_UNIT_COMPILER): FP_FULL, which is what the ./medaka it compiles
# answers when it runs as the emitter (runtime/medaka_cli_gc.c), and that binary
# is the builder of the builds after. So the units a two-stage build stores are
# the ones the next one-stage build finds.
#
# The store is one directory for the box, as the module store is: a key holds the
# compiler's fingerprint, the module's source and what its imports hand on, and
# no path.
#
# A unit's key changes whenever anything it imports does, and its IR mostly does
# not: a comment in a module everything imports gives every unit a new key and
# the same text. So a unit is compiled under the digest of its IR, from
# <store>/ir/<digest>.ll into <store>/objects-<toolchain and flags>/<digest>.o,
# and <key>.sum holds the digest: a unit that was not lowered is not hashed,
# copied or compiled, and one that was lowered into the text it had costs its
# hashing. The bitcode carries the path of the file it was compiled from, which
# then names the text and is the same in every tree, so the link cache serves a
# unit wherever its text is unchanged.
UNIT_STORE_SHARED="$MEDAKA_SCRATCH/medaka-unit-store"
UNIT_STORE_DAYS=2
UNIT_DIR="$WORK/units"
UNITS=0
UNIT_STORE=""
UNITS_ASKED="${MEDAKA_BUILD_UNITS:-}"
if [ -z "$UNITS_ASKED" ]; then
  UNITS_ASKED=1
  [ -z "${CI:-}" ] || UNITS_ASKED=0
fi
if [ "$UNITS_ASKED" = "1" ] && [ -n "$PCG_BIN" ]; then
  UNITS=1
  UNIT_STORE="${MEDAKA_UNIT_STORE-$UNIT_STORE_SHARED}"
  # The link reads the objects' paths from a response file, which splits at blanks.
  case "$UNIT_STORE$UNIT_DIR" in *[!A-Za-z0-9_./+,:@=-]*) UNITS=0 ;; esac
fi
# The cutoff goes with units: without it an edit to a module many others import
# has each of them checked again, and a unit build waits on that. It is the
# builder's alone (builder_emit), the one emit that reads a module store.
STORE_CUTOFF="${MEDAKA_STORE_CUTOFF:-$UNITS}"
# A CLI built a unit at a time is not the binary a whole-program build of the
# same sources links, so the build cache keeps the two apart.
if [ "$UNITS" = "1" ]; then
  CLI_KEY="${CLI_KEY:+$CLI_KEY-units}"
  CLI_RECIPE="$CLI_RECIPE-units"
  CLI_KEY_ONE="${CLI_KEY_ONE:+$CLI_KEY_ONE-units}"
  # A switch that changes what a unit hands on changes the binary, and no cache
  # name holds it: such a build reads no cache entry and writes none.
  if [ -n "${MEDAKA_UNIT_BODIES:-}${MEDAKA_UNIT_BODY_LIMIT:-}${MEDAKA_UNIT_SITES:-}${MEDAKA_UNIT_HIDE:-}" ]; then
    CLI_KEY=""
    CLI_KEY_ONE=""
  fi
fi

# unit_dirs: an empty $UNIT_DIR for an emit to list its units in, and the store.
unit_dirs() {
  rm -rf "$UNIT_DIR"
  mkdir -p "$UNIT_DIR"
  [ -z "$UNIT_STORE" ] || mkdir -p "$UNIT_STORE" 2>/dev/null
}

# unit_place SRC DST: DST holds SRC's bytes, put there whole.
unit_place() {
  ln "$1" "$2" 2>/dev/null && return 0
  [ -f "$2" ] && return 0
  cp "$1" "$2.tmp.$$" 2>/dev/null && mv -f "$2.tmp.$$" "$2"
}

# unit_link <entry.ll> <out-binary> <-O level> <errfile> [extra clang args ...]:
# pcg_link for a program that came as units.
unit_link() {
  _ull="$1"; _uout="$2"; _uopt="$3"; _uerr="$4"
  shift 4
  case "$_ull"  in /*) ;; *) _ull="$PWD/$_ull" ;; esac
  case "$_uout" in /*) ;; *) _uout="$PWD/$_uout" ;; esac
  case "$_uerr" in /*) ;; *) _uerr="$PWD/$_uerr" ;; esac
  _udir="$WORK/unit.$$"
  rm -rf "$_udir"
  mkdir -p "$_udir" || { echo "units: cannot create $_udir" >>"$_uerr"; return 1; }
  _utag="$(pcg_key_text unit-objects-v1 "$_uopt" -flto=thin $GC_SECTION_CFLAGS | pcg_digest)" \
    || { echo "units: no digest for the object directory" >>"$_uerr"; return 1; }
  _uobjdir="$UNIT_STORE/objects-$_utag"
  [ -z "$UNIT_STORE" ] || mkdir -p "$_uobjdir" "$UNIT_STORE/ir" || return 1
  PCG_MODE_USED="$PCG_MODE"
  PCG_PARTS_USED="$(wc -l < "$UNIT_DIR/manifest" | tr -d ' ')"
  (
    cd "$_udir" || exit 1
    _ut0="$(date +%s)"
    : > objs; : > todo; : > tohash
    # The digests of the units that have none yet: those this run lowered.
    if [ -n "$UNIT_STORE" ]; then
      while IFS= read -r _u; do
        case "$_u" in
          "$UNIT_STORE"/*.ll) [ -s "${_u%.ll}.sum" ] || printf '%s\n' "$_u" >> tohash ;;
        esac
      done < "$UNIT_DIR/manifest"
    fi
    if [ -s tohash ]; then
      pcg_hash_files < tohash > hashed 2>/dev/null || { echo "units: cannot hash the units' IR" >>"$_uerr"; exit 1; }
      while read -r _us _u; do
        case "$_us" in *[!0-9a-f]*|'') echo "units: no digest for $_u" >>"$_uerr"; exit 1 ;; esac
        printf '%s\n' "$_us" > "${_u%.ll}.sum.tmp.$$" && mv -f "${_u%.ll}.sum.tmp.$$" "${_u%.ll}.sum" || exit 1
      done < hashed
    fi
    while IFS= read -r _u; do
      _ui="$_u"; _uo="$_u.o"
      if [ -n "$UNIT_STORE" ]; then
        case "$_u" in
          "$UNIT_STORE"/*.ll)
            _us=
            read -r _us < "${_u%.ll}.sum" || :
            [ "${#_us}" = 64 ] || { echo "units: no digest for $_u" >>"$_uerr"; exit 1; }
            _ui="$UNIT_STORE/ir/$_us.ll"; _uo="$_uobjdir/$_us.o"
            [ -f "$_ui" ] || unit_place "$_u" "$_ui" || { echo "units: cannot place $_ui" >>"$_uerr"; exit 1; } ;;
        esac
      fi
      printf '%s\n' "$_uo" >> objs
      [ -s "$_uo" ] || printf '%s\n%s\n' "$_ui" "$_uo" >> todo
    done < "$UNIT_DIR/manifest"
    # Two modules of declarations alone lower to the same IR, so they share an
    # object, and lld takes a bitcode file once.
    awk '!seen[$0]++' objs > objs.once && mv -f objs.once objs || exit 1
    # A pool of $MEDAKA_CODEGEN_JOBS workers, each taking every JOBSth unit, as
    # pcg_link compiles partitions. An object is renamed into place whole.
    _j=0
    while [ "$_j" -lt "$MEDAKA_CODEGEN_JOBS" ]; do
      (
        _k=0
        while IFS= read -r _u && IFS= read -r _uo; do
          if [ $(( _k % MEDAKA_CODEGEN_JOBS )) = "$_j" ]; then
            if "$CC" -x ir "$_uopt" -flto=thin -c $GC_SECTION_CFLAGS "$_u" -o "$_uo.tmp.$$.$_k" 2>"err.$_k" \
               && [ -s "$_uo.tmp.$$.$_k" ] && mv -f "$_uo.tmp.$$.$_k" "$_uo"
            then :
            else rm -f "$_uo.tmp.$$.$_k"; : > "failed.$_k"
            fi
          fi
          _k=$(( _k + 1 ))
        done < todo
      ) &
      _j=$(( _j + 1 ))
    done
    wait
    for _uf in failed.*; do
      [ -e "$_uf" ] || continue
      echo "units: unit ${_uf#failed.} of the units to compile produced no ThinLTO object:" >>"$_uerr"
      cat "err.${_uf#failed.}" >>"$_uerr" 2>/dev/null
      exit 1
    done
    # The entry unit is compiled under one name in every build, for the reason a
    # partition is: the bitcode carries it.
    ln "$_ull" entry.ll 2>/dev/null || cp "$_ull" entry.ll || exit 1
    if ! pcg_cached_compile entry.ll "$_uopt" entry.err; then
      echo "units: the entry unit produced no ThinLTO object:" >>"$_uerr"
      cat entry.err >>"$_uerr" 2>/dev/null
      exit 1
    fi
    _ut1="$(date +%s)"
    _rtd="$ROOT/runtime"
    rm -f runtime-src
    ln -s "$ROOT/runtime" runtime-src 2>/dev/null && [ -f runtime-src/medaka_rt.c ] && _rtd=runtime-src
    rt_objects "$_uopt" "$_rtd" "$_uerr" || exit 1
    # $PCG_LTO_LDFLAGS and the GC flag vars are deliberately unquoted word lists.
    "$CC" -pthread "$_uopt" -flto=thin $PCG_LTO_LDFLAGS "$@" $GC_SECTION_CFLAGS $GC_CFLAGS \
          @objs entry.ll.o @rtobjs $GC_LIBS "$GC_SECTION_LDFLAGS" -lm -o "$_uout" 2>>"$_uerr"
    _urc=$?
    # MEDAKA_UNIT_IMPORTS=<file>: what lld compiles each unit against beside its own
    # text, one `<unit's object> <module>` a line: the unit is compiled again whenever
    # that module changes (see CROSS-PARTITION IMPORTING). The runtime's first object,
    # the functions marked, is left out; every unit may read it. Asked of the linker
    # itself, in a second link that stops at its index, and under the `hot` policy
    # only: the other imports by design.
    if [ "$_urc" = 0 ] && [ -n "${MEDAKA_UNIT_IMPORTS:-}" ] && [ -n "$UNIT_STORE" ] && [ "$PCG_IMPORT" = hot ]; then
      mkdir -p imports
      "$CC" -pthread "$_uopt" -flto=thin $PCG_LTO_LDFLAGS "$@" $GC_SECTION_CFLAGS $GC_CFLAGS \
            @objs entry.ll.o @rtobjs $GC_LIBS "$GC_SECTION_LDFLAGS" -lm -o imports/out \
            -Wl,--thinlto-index-only -Wl,--thinlto-emit-imports-files \
            "-Wl,--thinlto-prefix-replace=$_uobjdir/;$PWD/imports/" 2>>"$_uerr" \
        || { echo "units: the link that lists imports failed" >>"$_uerr"; exit 1; }
      for _uf in imports/*.imports; do
        [ -e "$_uf" ] || continue
        _un="${_uf#imports/}"
        sed -e '/^rt\/0\.o$/d' -e "s|^|${_un%.imports} |" "$_uf"
      done > "$MEDAKA_UNIT_IMPORTS"
    fi
    echo "  codegen: $PCG_PARTS_USED units and the entry; $(wc -l < tohash | tr -d ' ') lowered, $(( $(wc -l < todo | tr -d ' ') / 2 )) compiled, the entry $PCG_LAST, in $(( _ut1 - _ut0 ))s; ThinLTO link $(( $(date +%s) - _ut1 ))s."
    exit "$_urc"
  ) || return 1
  # What this build used is the store's newest: unit_store_evict goes by access
  # times, and a unit that was not lowered was not read. The list of keys a unit
  # is found by (<weak key>.keys) is not named by the manifest; one that goes is
  # written again by the next lowering of its unit.
  if [ -n "$UNIT_STORE" ]; then
    sed -n 's/\.ll$//p' "$UNIT_DIR/manifest" | awk '{ print $0 ".ll"; print $0 ".rows"; print $0 ".facts"; print $0 ".iface"; print $0 ".reads"; print $0 ".sum"; print $0 ".kept" }' \
      | xargs touch -a -c 2>/dev/null || true
  fi
  return 0
}

# cli_link: the link of ./medaka, from units when the builder listed them.
cli_link() {
  if [ "$UNITS" = "1" ] && [ -s "$UNIT_DIR/manifest" ]; then unit_link "$@"; else pcg_link "$@"; fi
}

# Nothing in the compiler deletes a unit, so this does, once a day, as
# module_store_evict does for the module store. A store named by MEDAKA_UNIT_STORE
# is the caller's.
unit_store_evict() {
  [ "${MEDAKA_UNIT_STORE+set}" = set ] && return 0
  [ -d "$UNIT_STORE_SHARED" ] || return 0
  [ -z "$(find "$UNIT_STORE_SHARED/.swept" -mtime -1 2>/dev/null)" ] || return 0
  : > "$UNIT_STORE_SHARED/.swept" 2>/dev/null || return 0
  find "$UNIT_STORE_SHARED" -type f ! -name .swept -atime +"$UNIT_STORE_DAYS" -delete 2>/dev/null
  return 0
}

# ---- THE STDLIB'S INTERFACE FILES ----------------------------------------------
#
# Every build ends by writing them (see the end of the script), which checks the
# whole stdlib. Two things keep that off the build's critical path where they can:
#
#   * The files are left alone when a binary made as this one wrote them from these
#     sources (iface_maker): a tree linked again for a new commit, a new day or an
#     evicted cache entry has another binary and the same files.
#   * The set such a binary writes from given sources is kept in the build cache
#     (iface_key and its neighbours in test/lib/interface_stamp.sh), so a build that
#     restores a cached binary restores its set too.
#   * A one-stage build that links has a second job for the new binary, the package
#     emit, and runs the two together (iface_begin).
IFACE_STAMP="$ROOT/.medaka/stdlib-interfaces.stamp"
IFACE_PID=""
# Sets kept. One is some 5 MB, and only a restored binary asks for its set.
IFACE_CACHE_MAX=12

# iface_maker BINARY: one word for what made BINARY, beside its sources. A binary the
# build cache has a name for is named by that name less the commit and the date,
# which no interface file holds: two links that differ in nothing else write the
# same files. A binary the cache has no name for (CLI_KEY is empty: a source moved,
# a switch no name holds, a link in another mode than the one asked for) is named
# by its bytes.
iface_maker() {
  if [ -n "$CLI_KEY" ]; then printf '%s\n' "$CLI_RECIPE"
  else hash_stream < "$1" 2>/dev/null | cut -d' ' -f1
  fi
}

# iface_make BINARY SOURCES LOG: the stdlib's interface files as BINARY writes them
# from SOURCES: the cached set, or else written by BINARY and then cached. LOG gets
# what the write printed, and LOG.how says which of the two it was.
iface_make() {
  _im_key="$(iface_key "$CACHE_DIR" "$(iface_maker "$1")" "$2")"
  if iface_restore "$CACHE_DIR" "$_im_key" "$ROOT/stdlib"; then
    echo "restored from the build cache ($_im_key)" > "$3.how"
    return 0
  fi
  MEDAKA_ROOT="$ROOT" "$1" interface write --stdlib >"$3" 2>&1 || return 1
  iface_store "$CACHE_DIR" "$_im_key" "$ROOT/stdlib" "$IFACE_CACHE_MAX"
  echo "written by $OUT" > "$3.how"
}

# iface_begin BINARY: start iface_make with BINARY, which is $OUT's bytes under
# another name, when the end of the script would run it. The stamp goes first, so
# an interrupted build leaves none.
iface_begin() {
  [ "$CLI_STAMP_APPLIES" = "1" ] || return 0
  _ib_sources=""
  [ "${CLI_FP:-}" = "$FP_COMPILER" ] && _ib_sources="$FP_COMPILER"
  iface_fresh "$IFACE_STAMP" "$ROOT/stdlib" "$(iface_maker "$1")" "$_ib_sources" && return 0
  rm -f "$IFACE_STAMP"
  iface_make "$1" "$_ib_sources" "$WORK/iface.out" &
  IFACE_PID=$!
}

# iface_drop: let a write that was begun finish and forget it, so the end of the
# script decides again. Its files are whole either way; a stamp is what it lacks.
iface_drop() {
  [ -n "$IFACE_PID" ] || return 0
  wait "$IFACE_PID" 2>/dev/null
  IFACE_PID=""
}

# ---- THE STDLIB PACKAGE: emitted once per build, compiled once per distinct text ----
#
# `medaka` links the package beside its own whole-program copy of the stdlib: the
# package object defines `mdk_pkg` (the record a loader reads) and nothing else
# global (it defines no site table: `medaka` keeps its own `mdk_site_files`, which the
# loader joins with the file ids the package's interface names), so the two copies never collide. The emitter's package mode (MEDAKA_EMIT_HALF=package, llvm_emit_modules_main.mdk)
# emits it from THIS tree's stdlib, so the fingerprint it carries names the sources
# `medaka` was built from.
#
# It is compiled as ONE native module (`clang -O2 -c`, no LTO), not partitioned: every
# package symbol is `internal`, and pcg_partition promotes a symbol that crosses a
# partition boundary to `hidden`, which a static link still counts as a definition of
# the name the CLI's own copy defines. Measured: see compiler/PERF-BASELINE.md. The
# cost is paid once per distinct IR, because the object is served from the partition
# cache by the IR's digest, the toolchain and the -O level, and the whole job runs
# beside the CLI's own emit, which takes longer.
#
# The emit itself is skipped when that cache holds an object under pkg_key, which
# names the emit's inputs instead of its output.
#
# `-u mdk_pkg` keeps the record when nothing in `medaka` names it yet: the linker
# would otherwise drop its section, and with it the strong definition that must
# replace runtime/vm/package.c's weak default.
case "$(uname -s)" in
  Darwin) PKG_LDFLAG="-Wl,-u,_mdk_pkg" ;;
  *) PKG_LDFLAG="-Wl,-u,mdk_pkg" ;;
esac

# pkg_build <dir> <-O level>: leaves <dir>/package.o, or the reason in <dir>/error.
# 2, with nothing compiled, when the builder is printing the package too
# (BUILDER_PKG_PID) and its text is not this one: see THE CODE GENERATOR IN ONE STAGE.
# PKG_WITH, when set, is a `medaka` to emit it with in place of $EMITTER.
PKG_WITH=""
# No collection headroom for this emit (runtime/medaka_gc_headroom.c says why).
pkg_emit() {
  if [ -n "$PKG_WITH" ]; then
    # It reads no interface file: the stdlib's are being written while this runs
    # (iface_begin), and the ones they replace are another binary's, which this one
    # refuses.
    MEDAKA_GC_HEADROOM="${MEDAKA_GC_HEADROOM:-1}" MEDAKA_NO_INTERFACE=1 \
      MEDAKA_EMITTER_MODE=1 MEDAKA_EMIT_HALF=package "$PKG_WITH" "$RUNTIME" "$CORE" "$STDLIB"
  else
    MEDAKA_GC_HEADROOM="${MEDAKA_GC_HEADROOM:-1}" \
      MEDAKA_EMIT_HALF=package "$EMITTER" "$RUNTIME" "$CORE" "$STDLIB"
  fi
}

# pkg_key <-O level>: everything package.o is a function of. The emitter is named by
# its bytes, because a seed-bootstrapped one carries no stamp. The sources are what
# the package mode loads: runtime.mdk, core.mdk and every other non-test module
# under stdlib/. Every MEDAKA_* and MDK_* variable is hashed, less those that only
# steer this script, so one the emitter comes to read cannot be left out. The rest
# is what pcg_cached_compile keys its object on.
pkg_key() {
  _pk_emitter="$(pcg_digest < "$EMITTER")" || return 1
  _pk_stdlib="$( ( cd "$ROOT" && find -H stdlib \( -name '*.mdk' -not -name '*_test.mdk' -o -name medaka.toml \) -print | LC_ALL=C sort | named_contents ) | pcg_digest)" || return 1
  _pk_env="$(env | grep -E '^(MEDAKA|MDK)_' \
    | grep -vE '^MEDAKA_(SCRATCH|BUILD_CACHE_DIR|BUILD_CACHE_MAX|PARTITION_CACHE|PARTITION_CACHE_MAX|CODEGEN_JOBS|CODEGEN_PARTS|PARALLEL_CODEGEN|LLVM_BINDIR|TWO_STAGE|EMIT_HALF|MODULE_STORE)=' \
    | LC_ALL=C sort)"
  printf '%s\n' 'package-emit-v1' "$_pk_emitter" "$_pk_stdlib" "$ABI_VERSION" \
    'MEDAKA_EMIT_HALF=package' "$_pk_env" "$1" \
    "$GC_SECTION_CFLAGS" "$FP_TOOLCHAIN" "$CC" "$PCG_TARGET" \
    "${MACOSX_DEPLOYMENT_TARGET:-}" "${SDKROOT:-}" "${CCC_OVERRIDE_OPTIONS:-}" | pcg_digest
}

# pkg_object_get <key> <dest>: copy the stored object to <dest> and check the COPY
# against its digest, since another build may replace or evict the entry meanwhile.
pkg_object_get() {
  _pk_cached="$PCG_OBJECT_CACHE_DIR/$1.o"
  if [ -f "$_pk_cached" ] \
     && _pk_expected="$(cat "$PCG_OBJECT_CACHE_DIR/$1.sha" 2>/dev/null)" \
     && cp "$_pk_cached" "$2" 2>/dev/null \
     && [ -s "$2" ] \
     && _pk_actual="$(pcg_digest < "$2")" \
     && [ "$_pk_actual" = "$_pk_expected" ]; then
    touch "$_pk_cached" 2>/dev/null || true
    return 0
  fi
  rm -f "$2"
  return 1
}

# pkg_object_put <key> <object>: publish through temporary names; never fatal.
pkg_object_put() {
  _pk_tmp="$(mktemp "$PCG_OBJECT_CACHE_DIR/.pcg.XXXXXXXXXX" 2>/dev/null)" || return 0
  if cp "$2" "$_pk_tmp.o" 2>/dev/null \
     && pcg_digest < "$_pk_tmp.o" > "$_pk_tmp.sha" \
     && [ -s "$_pk_tmp.sha" ]; then
    mv -f "$_pk_tmp.o" "$PCG_OBJECT_CACHE_DIR/$1.o" 2>/dev/null \
      && mv -f "$_pk_tmp.sha" "$PCG_OBJECT_CACHE_DIR/$1.sha" 2>/dev/null || true
  fi
  rm -f "$_pk_tmp" "$_pk_tmp.o" "$_pk_tmp.sha" 2>/dev/null || true
  return 0
}

pkg_build() {
  _pk_dir="$1"; _pk_opt="$2"
  _pk_t0="$(date +%s)"
  _pk_key=
  # A one-stage build emits with the binary it has just linked (PKG_WITH), whose
  # bytes no earlier build had, so there is nothing to look up.
  if [ -n "$PCG_OBJECT_CACHE_DIR" ] && [ -z "$PKG_WITH" ]; then
    _pk_key="$(pkg_key "$_pk_opt")" || _pk_key=
  fi
  # FORCE_EMITTER_REBUILD asks for both stages to be real.
  if [ -n "$_pk_key" ] && [ "$FORCE_EMITTER_REBUILD" != "1" ] \
     && pkg_object_get "$_pk_key" "$_pk_dir/package.o"; then
    printf 'hit (emit skipped; %s bytes of object; %ss)\n' \
      "$(wc -c < "$_pk_dir/package.o" | tr -d ' ')" "$(( $(date +%s) - _pk_t0 ))" > "$_pk_dir/summary"
    return 0
  fi
  if ! pkg_emit > "$_pk_dir/package" 2>"$_pk_dir/error"; then
    return 1
  fi
  if ! abi_matches "$_pk_dir/package"; then
    echo "package IR does not match runtime ABI $ABI_VERSION; $ABI_RAISE_HELP" > "$_pk_dir/error"
    return 1
  fi
  # Compared before it is compiled: text that differs is compiled by the two-stage
  # build that follows, beside its CLI emit.
  if [ -n "${BUILDER_PKG_PID:-}" ]; then
    wait "$BUILDER_PKG_PID" && cmp -s "$_pk_dir/builder.package" "$_pk_dir/package" || return 2
  fi
  _pk_t1="$(date +%s)"
  ( cd "$_pk_dir" || exit 1
    pcg_cached_compile package "$_pk_opt" error ""
    _pk_rc=$?
    printf '%s' "$PCG_LAST" > status
    exit "$_pk_rc" ) || return 1
  [ -s "$_pk_dir/package.o" ] || { echo "package: no object produced" > "$_pk_dir/error"; return 1; }
  # Not stored when an input may have changed between the key and the emit.
  if [ -n "$_pk_key" ] && ! sources_moved && [ "$(pkg_key "$_pk_opt")" = "$_pk_key" ]; then
    pkg_object_put "$_pk_key" "$_pk_dir/package.o"
  fi
  printf '%s (%s bytes of IR; emit %ss, %s %ss)\n' \
    "$(cat "$_pk_dir/status")" "$(wc -c < "$_pk_dir/package" | tr -d ' ')" \
    "$(( _pk_t1 - _pk_t0 ))" "$(cat "$_pk_dir/status")" "$(( $(date +%s) - _pk_t1 ))" > "$_pk_dir/summary"
}

trim_unit() {
  f="$1"
  if [ "$(tail -c 3 "$f" | od -An -tx1 | tr -d ' \n')" = "28290a" ]; then
    head -c $(( $(wc -c < "$f") - 3 )) "$f" > "$f.trim" && mv "$f.trim" "$f"
  fi
}

abi_matches() {
  [ "$(head -n 1 "$1")" = "; mdk-abi-version $ABI_VERSION" ]
}

# What to do about IR of another ABI that this tree's own emitter prints: its
# abiVersion and the C header differ, or the seed is of neither.
ABI_RAISE_HELP="if this tree raises the runtime ABI version (abiVersion, compiler/backend/runtime_layout.mdk), run: sh test/refresh_seed.sh --raise-abi"

# The existing $EMITTER can be too old to parse current source after a parser
# change (it crashes with "parse error" re-emitting the graph).  The gzipped seed
# carries the current parser, so re-bootstrap the emitter from it ONCE and retry.
# A genuine syntax error in source fails the retry too (the seed emitter can't
# parse it either), so this never masks a real parse error.
RESEEDED=0
reseed_emitter() {
  [ "$RESEEDED" = "1" ] && return 1
  RESEEDED=1
  rm -f "$EMITTER_TOOLCHAIN_STAMP" || return 1
  echo "  existing emitter is incompatible with current source or runtime — re-bootstrapping from the gzipped seed ..."
  SEED_TOLERANT=1 sh "$ROOT/test/bootstrap_from_seed.sh" "$EMITTER" tolerant
  _reseed_rc=$?
  # This binary carries no stamp, so no .srcstamp may vouch for it either: the next
  # build then replaces it.
  EMITTER_FP=""
  [ "$_reseed_rc" = 0 ] && [ -x "$EMITTER" ]
}

# The builder keeps its typecheck results, per module, in the directory
# MEDAKA_MODULE_STORE names (compiler/driver/module_store.mdk); an empty value
# turns it off. The default is one directory for the box. An entry is addressed
# by its key, which holds the module's source, the sources of all it imports and
# the builder's own fingerprint, so every tree with that builder is served what
# any of them checked, and a tree that returns to an earlier version of a module
# finds it. Only this function writes there, and every graph it compiles is this
# project's: the key says nothing of which project a module belongs to.
# Deleting the directory costs the next builds their time and nothing else.
MODULE_STORE_SHARED="$MEDAKA_SCRATCH/medaka-module-store"
MODULE_STORE_DAYS=2

# Nothing in the compiler deletes an entry, so this does, once a day: every file
# of the box's store that no build has read for more than MODULE_STORE_DAYS full
# days. The filesystem's access times say so (relatime keeps them to within a
# day); where they are not kept, an entry lasts that long from its write and is
# then checked again. A store named by MEDAKA_MODULE_STORE is the caller's.
module_store_evict() {
  [ "${MEDAKA_MODULE_STORE+set}" = set ] && return 0
  # The store this script kept in each tree before the box had one.
  rm -rf "$ROOT/.medaka/module-store"
  [ -d "$MODULE_STORE_SHARED" ] || return 0
  [ -z "$(find "$MODULE_STORE_SHARED/.swept" -mtime -1 2>/dev/null)" ] || return 0
  : > "$MODULE_STORE_SHARED/.swept" 2>/dev/null || return 0
  find "$MODULE_STORE_SHARED" -type f ! -name .swept -atime +"$MODULE_STORE_DAYS" -delete 2>/dev/null
  find "$MODULE_STORE_SHARED" -mindepth 2 -type d -empty -delete 2>/dev/null
  return 0
}

# builder_emit BINARY OUT_LL ERR_FILE TARGET_MDK: a `medaka` as the emitter, over
# a graph. 0: IR that fits the runtime. 3: it rejected the tree (a parse error or a
# diagnostic, in ERR_FILE). 4: it crashed, or its IR is for another ABI.
#
# The builder runs without the Core lint unless MEDAKA_CORE_LINT says otherwise. The
# lint checks the passes of the compiler that runs it, which are the builder's
# here. This tree's passes are linted where the tree's own compiler emits the CLI
# graph: in a two-stage build, which CI takes (emit_graph). The stdlib package the
# new binary emits in a one-stage build runs under no lint (pkg_emit sets none, and
# the emitter's default is never). Off, the emit of
# the CLI graph took 47.7 s and 62.5 CPU-s against 55.2 s and 71 with it on
# (2026-12-22, two alternating pairs), and printed the same IR.
#
# It also runs with MEDAKA_EMIT_AUDIT=0 unless that says otherwise: the emitter
# then neither validates its Core nor audits the text it prints, both checks on
# compiler defects that the tree's own compiler makes in CI. Off, the same emit,
# with no module store, took 143.9 and 141.9 G instructions against 159.1 both
# times, and 57.1 and 52.3 CPU-s against 64.3 and 61.2 (2026-12-22, two
# alternating pairs), and printed the same IR.
# build_note ERR SECONDS: one line for this emission in the box's notes of them
# ($MEDAKA_SCRATCH/medaka-build-notes): when, how long the emitter took, the tree, and
# what the emitter said of its stores and units, which is the path the emission took
# and what its lowering was owed to. A census of real builds reads it. No build does,
# and a line that cannot be written is not missed. Past 4 MB the notes are cut to
# their last half.
build_note() {
  build_said "emit ${2}s"
  note_line "$2" "$(grep '^module store: \|^units: ' "$1" | tr '\n\t' '| ')"
}

# build_line: the line of the build that ends here, after those of its emissions:
# its whole time and what build_said gathered, behind the word `build:`.
build_line() {
  note_line "$(( $(date +%s) - BUILD_T0 ))" "build: ${BUILD_SAID}generation $BUILDER_GENERATION"
}

# note_line SECONDS TEXT: one line of the notes.
note_line() {
  _bn="$MEDAKA_SCRATCH/medaka-build-notes"
  printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$ROOT" "$2" >> "$_bn" 2>/dev/null || return 0
  if [ "$(wc -c < "$_bn" 2>/dev/null || echo 0)" -gt 4194304 ]; then
    tail -c 2097152 "$_bn" > "$_bn.$$" 2>/dev/null && mv "$_bn.$$" "$_bn" 2>/dev/null
  fi
  return 0
}

# ---- THE RECORD THAT GOES WITH A BINARY ----
#
# An emission plans against the record of the last one in its tree
# (compiler/tools/program_record.mdk), and a tree the cache gave its
# binary has emitted nothing: its first build after an edit would emit the whole
# program. So an emission also leaves its record in $UNIT_DIR under a name that holds
# no path (base-<id>.rec, base-<id>.ll); record_store keeps the pair with the binary
# it made, and record_restore puts the pair of a restored binary where this tree's
# emissions look when the store holds no record of their own (MEDAKA_UNIT_BASE).
# The pair is a shortcut the emitter checks before it plans from it: nothing here
# fails a build, and a pair that is lost costs one emission of the whole program.
# pair_keep: leave the pair of this build's last emission in the tree, where its
# own emissions look when their record is gone and where builder_from_kin in another
# tree finds it.
pair_keep() {
  [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${CI:-}" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] || return 0
  ls "$UNIT_DIR"/base-*.rec >/dev/null 2>&1 || return 0
  _pkp="$BASE_RECORD_DIR.new.$$"
  rm -rf "$BASE_RECORD_DIR".new.[0-9]*
  if mkdir -p "$_pkp" && cp "$UNIT_DIR"/base-*.rec "$UNIT_DIR"/base-*.ll "$_pkp/" 2>/dev/null; then
    rm -rf "$BASE_RECORD_DIR"
    mv "$_pkp" "$BASE_RECORD_DIR" 2>/dev/null || rm -rf "$_pkp"
  else
    rm -rf "$_pkp"
  fi
  return 0
}

# record_store KEY: keep the pair the last emission left, under the binary's key.
record_store() {
  [ -n "$CACHE_DIR" ] && [ -n "$1" ] || return 0
  ls "$UNIT_DIR"/base-*.rec >/dev/null 2>&1 || return 0
  _rs="$CACHE_DIR/$1.record.tar"
  ( cd "$UNIT_DIR" && tar -cf "$_rs.new.$$" base-*.rec base-*.ll ) 2>/dev/null \
    && mv -f "$_rs.new.$$" "$_rs" 2>/dev/null \
    || rm -f "$_rs.new.$$"
  return 0
}

# record_restore KEY: this tree's pair becomes the one kept under KEY; false when
# none is.
record_restore() {
  [ -n "$CACHE_DIR" ] && [ -n "$1" ] && [ -f "$CACHE_DIR/$1.record.tar" ] || return 1
  _rr="$BASE_RECORD_DIR.new.$$"
  rm -rf "$_rr"
  mkdir -p "$_rr" 2>/dev/null || return 1
  if ( cd "$_rr" && tar -xf "$CACHE_DIR/$1.record.tar" ) 2>/dev/null; then
    rm -rf "$BASE_RECORD_DIR"
    mv "$_rr" "$BASE_RECORD_DIR" 2>/dev/null && return 0
  fi
  rm -rf "$_rr"
  return 1
}

builder_emit() {
  [ "${MEDAKA_MODULE_STORE+set}" = set ] || mkdir -p "$MODULE_STORE_SHARED" 2>/dev/null
  # Units for the CLI's graph alone (see UNITS): any other graph is one module.
  _be_units=0
  if [ "$UNITS" = "1" ] && [ "$4" = "$CLI" ]; then
    _be_units=1
    unit_dirs
  fi
  _be_t0="$(date +%s)"
  MEDAKA_MODULE_STORE="${MEDAKA_MODULE_STORE-$MODULE_STORE_SHARED}" MEDAKA_STORE_CUTOFF="$STORE_CUTOFF" \
    MEDAKA_EMIT_UNITS="$_be_units" MEDAKA_UNIT_DIR="$UNIT_DIR" MEDAKA_UNIT_STORE="$UNIT_STORE" MEDAKA_UNIT_COMPILER= \
    MEDAKA_UNIT_JOBS="$MEDAKA_UNIT_JOBS" MEDAKA_UNIT_BASE="$UNIT_BASE" \
    MEDAKA_CORE_LINT="${MEDAKA_CORE_LINT:-0}" MEDAKA_EMIT_AUDIT="${MEDAKA_EMIT_AUDIT:-0}" \
    MEDAKA_EMITTER_MODE=1 "$1" "$RUNTIME" "$CORE" "$4" "$SELFHOST" "$STDLIB" > "$2" 2>"$3"
  _be_rc="$?"
  [ "$_be_rc" = 0 ] && [ "$_be_units" = 1 ] && build_note "$3" "$(( $(date +%s) - _be_t0 ))"
  case "$_be_rc" in
    0) grep '^module store: \|^units: ' "$3" >&2
       abi_matches "$2" && return 0
       echo "the builder's IR does not match runtime ABI $ABI_VERSION" >> "$3"
       return 4 ;;
    1|3) return 3 ;;
    *) return 4 ;;
  esac
}

# emit_graph OUT_LL ERR_FILE TARGET_MDK — run the emitter over a graph; on
# failure, reseed once and retry. Returns the (final) emitter exit status.
#
# The tree's own emitter lints the Core after every pass unless MEDAKA_CORE_LINT
# says otherwise: an emitter's default checks only the program its last pass
# leaves, and this emit is the one that checks this tree's passes one by one over
# the compiler's own source (builder_emit).
emit_graph() {
  out_ll="$1"; err_file="$2"; target="$3"
  if [ "$ONE_STAGE" = "1" ]; then
    builder_emit "$BUILDER" "$out_ll" "$err_file" "$target"
    return $?
  fi
  # This tree's emitter compiles the CLI a unit at a time under UNITS, as the
  # compiler FP_FULL names when its stamp says it was built from these sources.
  _eg_units=0
  if [ "$UNITS" = "1" ] && [ "$target" = "$CLI" ] && [ -n "$EMITTER_FP" ] && [ "$EMITTER_FP" = "$FP_FULL" ]; then
    _eg_units=1
    unit_dirs
  fi
  _eg_t0="$(date +%s)"
  if MEDAKA_EMIT_UNITS="$_eg_units" MEDAKA_UNIT_DIR="$UNIT_DIR" MEDAKA_UNIT_STORE="$UNIT_STORE" MEDAKA_UNIT_COMPILER="$FP_FULL" \
     MEDAKA_UNIT_JOBS="$MEDAKA_UNIT_JOBS" MEDAKA_UNIT_BASE="$UNIT_BASE" MEDAKA_CORE_LINT="${MEDAKA_CORE_LINT:-1}" \
     "$EMITTER" "$RUNTIME" "$CORE" "$target" "$SELFHOST" "$STDLIB" > "$out_ll" 2>"$err_file"; then
    if [ "$_eg_units" = 1 ]; then
      build_note "$err_file" "$(( $(date +%s) - _eg_t0 ))"
      grep '^units: ' "$err_file" >&2
    fi
    abi_matches "$out_ll" && return 0
    echo "emitter IR does not match runtime ABI $ABI_VERSION" >> "$err_file"
  fi
  # A reseeded emitter is another compiler: it emits the whole program.
  rm -rf "$UNIT_DIR"
  reseed_emitter || return 1
  echo "  retrying emit with the seed-bootstrapped emitter ..."
  MEDAKA_CORE_LINT="${MEDAKA_CORE_LINT:-1}" "$EMITTER" "$RUNTIME" "$CORE" "$target" "$SELFHOST" "$STDLIB" > "$out_ll" 2>"$err_file" || return 1
  if ! abi_matches "$out_ll"; then
    echo "seed-bootstrapped emitter IR does not match runtime ABI $ABI_VERSION; $ABI_RAISE_HELP" >> "$err_file"
    return 1
  fi
}


# ---- STAGE A (WARM): existing emitter rebuilds itself from CURRENT source --------
# Skip ONLY when the emitter exists AND its stamp says it was built from exactly this
# compiler source AND runtime source (an up-to-date emitter re-emits byte-identically
# anyway; runtime/*.c is linked into the emitter binary, so it counts too — issue #182).
# It does NOT record the codegen path ($PCG_MODE) or the libgc link ($GC_LINK), so
# flipping MEDAKA_PARALLEL_CODEGEN or GC_PREFIX on an unchanged tree keeps the
# emitter the OTHER setting built; use FORCE_EMITTER_REBUILD=1 when switching. (The stamp's content is asserted
# byte-for-byte against a bare fingerprint by .github/actions/setup-medaka/action.yml,
# so it cannot carry a second field without that assertion moving in lockstep.)
# A build-cache hit above already wrote $SRC_STAMP, so it lands in this same skip arm.
STAMP_FP=""
[ -f "$SRC_STAMP" ] && STAMP_FP="$(cat "$SRC_STAMP" 2>/dev/null)"
# Whether ./medaka_emitter is this tree's: a one-stage build replaces it if not.
EMITTER_CURRENT=0
if [ -x "$EMITTER" ] && [ -n "$STAMP_FP" ] && [ "$STAMP_FP" = "$FP_FULL" ] && toolchain_matches "$EMITTER_TOOLCHAIN_STAMP"; then
  EMITTER_CURRENT=1
fi
# provenance_object EMITTER_FP: $PROV_O, the stamps of a `medaka` linked from this
# tree (see PROVENANCE OBJECT in stage B). EMITTER_FP is what the binary answers as
# the emitter.
PROV_C="$WORK/provenance.c"
PROV_O="$WORK/provenance.o"
provenance_object() {
  printf 'const char mdk_build_fingerprint_str[] = "%s";\nconst char mdk_build_commit_str[] = "%s";\nconst char mdk_build_date_str[] = "%s";\nconst long long mdk_gc_initial_heap_bytes = 134217728;\nconst char mdk_emitter_fingerprint_str[] = "%s";\n#include "%s"\n' \
    "$CLI_FP" "$BUILD_COMMIT" "$BUILD_DATE" "$1" "$ROOT/runtime/medaka_cli_gc.c" > "$PROV_C"
  "$CC" -c -O2 $GC_SECTION_CFLAGS $GC_CFLAGS "$PROV_C" -o "$PROV_O" 2>"$WORK/prov.err"
}

# ---- STAGE A BY THE BUILDER ------------------------------------------------------
#
# Stage A's product is this tree's source as an earlier medaka compiled it. The
# emitter that compiles itself gets there by printing its whole graph and compiling
# every module of it that changed, and then every module that imports from those.
# The builder gets there a unit at a time: it lowers the units whose key its store
# does not hold, and the link compiles those. After an edit to compiler/backend that
# is a few units where the other way is the whole program.
#
# What it links is the CLI, which runs as the emitter under that name, with the
# last build's stdlib package: an emitter prints a package and reads none. Stage B
# then goes as it does after any stage A, so ./medaka is the same bytes either way.
#
# Not taken, and stage A goes the other way, when: FORCE_EMITTER_REBUILD=1 (it asks
# for the emitter's own build), CI, EMITTER_OPT or MEDAKA_STAGE_A_UNITS=0 set, no
# units, no builder or no kept package, or the builder cannot compile this tree
# (which is what MEDAKA_TWO_STAGE=1 is for: see ONE STAGE).
#
# stage_a_by_builder: 0 with $EMITTER this tree's, 1 with nothing changed.
BUILDER_FAILED=0
stage_a_by_builder() {
  [ "$FORCE_EMITTER_REBUILD" != "1" ] && [ -z "${CI:-}" ] && [ "$UNITS" = "1" ] \
    && [ "$BUILDER_FAILED" != "1" ] && [ -z "${EMITTER_OPT:-}" ] && [ "${MEDAKA_STAGE_A_UNITS:-1}" != "0" ] \
    && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] \
    && [ -x "$BUILDER" ] && [ -s "$PKG_KEEP_DIR/package.o" ] || return 1
  _sb_t0="$(date +%s)"
  _sb_ll="$WORK/stage_a_cli.ll"
  _sb_pkg="$WORK/stage_a_package.o"
  _sb_new="$EMITTER.new.$$"
  echo "stage A: $BUILDER compiles this tree's emitter, a unit at a time ..."
  if ! builder_emit "$BUILDER" "$_sb_ll" "$WORK/stage_a.err" "$CLI"; then
    echo "stage A: the builder does not compile this tree, so the emitter compiles itself. It said:"
    sed -n '1,6p' "$WORK/stage_a.err"
    build_said "stage A: the builder does not compile this tree"
    rm -rf "$UNIT_DIR"
    return 1
  fi
  trim_unit "$_sb_ll"
  if [ ! -s "$_sb_ll" ] || sources_moved || ! cp "$PKG_KEEP_DIR/package.o" "$_sb_pkg" 2>/dev/null \
     || ! provenance_object "$FP_FULL"; then
    rm -rf "$UNIT_DIR"
    return 1
  fi
  rm -f "$_sb_new"
  if ! cli_link "$_sb_ll" "$_sb_new" "${CLI_OPT:--O2}" "$WORK/stage_a_cc.err" "$PROV_O" "$_sb_pkg" "$PKG_LDFLAG" \
     || ! grep -q MEDAKA_EMITTER_MODE "$_sb_new" 2>/dev/null; then
    echo "stage A: the builder's units did not link, so the emitter compiles itself. The link said:"
    sed -n '1,6p' "$WORK/stage_a_cc.err"
    build_said "stage A: the builder's units did not link"
    rm -f "$_sb_new"
    rm -rf "$UNIT_DIR"
    return 1
  fi
  rm -rf "$UNIT_DIR"
  if runtime_moved; then
    rm -f "$_sb_new"
    echo "FAIL: a file under runtime/ changed while the emitter was linked, so its stamp would be false; run the build again."; exit 1
  fi
  promote_binary "$_sb_new" "$EMITTER" "$EMITTER_TOOLCHAIN_STAMP" || exit 1
  EMITTER_FP="$FP_FULL"
  echo "stage A: $EMITTER is this tree's source as the builder compiled it ($PCG_MODE_USED, $(( $(date +%s) - _sb_t0 ))s for emit + link)."
  build_said "stage A: by the builder in $(( $(date +%s) - _sb_t0 ))s"
}

# A function, unindented: a one-stage build whose builder fails takes it late.
stage_a() {
if [ "$FROM_SEED" = "1" ] && [ "$FORCE_EMITTER_REBUILD" != "1" ] && [ -x "$EMITTER" ] && [ -z "$STAMP_FP" ] \
   && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ]; then
  echo "stage A: not taken — $EMITTER is the seed's build of this tree's emitter and compiles $OUT (FORCE_EMITTER_REBUILD=1 rebuilds it first)."
  # It carries no stamp, so it emits the whole program and vouches for no package.
  EMITTER_FP=""
  SEED_STAGE=1
  return 0
fi
if [ "$FORCE_EMITTER_REBUILD" != "1" ] && [ -x "$EMITTER" ] && [ -n "$STAMP_FP" ] && [ "$STAMP_FP" = "$FP_FULL" ] && toolchain_matches "$EMITTER_TOOLCHAIN_STAMP"; then
  echo "stage A: emitter up-to-date (source and toolchain fingerprints unchanged) — skipping rebuild."
  build_said "stage A: the emitter is current"
else
  if [ "$FORCE_EMITTER_REBUILD" = "1" ]; then
    echo "stage A: FORCE_EMITTER_REBUILD=1 — rebuilding emitter from current source ..."
  elif [ -z "$STAMP_FP" ]; then
    # It was copied in from another tree, or it is a stored builder the cold start
    # took as first emitter. Both are "provenance unknown" — rebuild rather than guess.
    echo "stage A: emitter provenance unknown (fresh bootstrap, or copied in from another tree) — rebuilding from current source ..."
  else
    echo "stage A: emitter source or toolchain changed since this emitter was built — rebuilding emitter from current source ..."
  fi
  if stage_a_by_builder; then
    EMITTER_CURRENT=1
    return 0
  fi
  STAGE_A_T0="$(date +%s)"
  EMIT_LL="$WORK/emitter.ll"
  if ! emit_graph "$EMIT_LL" "$WORK/emitA.err" "$DRIVER"; then
    echo "FAIL (emitter crashed re-emitting its own graph):"; cat "$WORK/emitA.err"; exit 1
  fi
  trim_unit "$EMIT_LL"
  [ -s "$EMIT_LL" ] || { echo "FAIL: empty IR for the emitter graph"; cat "$WORK/emitA.err"; exit 1; }
  # Staged NEXT TO the final target ($EMITTER's own directory), not under $WORK:
  # $WORK comes from mktemp -d, which (absent a same-filesystem TMPDIR) can land on
  # a different device than $ROOT (e.g. tmpfs /tmp vs the repo's real filesystem) —
  # a cross-device `mv` is NOT atomic (rename(2) EXDEV forces a copy). Staging
  # beside $EMITTER guarantees the final `mv` is a same-filesystem rename, so a
  # concurrent `make medaka` in this worktree (issue #1141) can race for LAST
  # WRITE but never observes a partially-written binary at the final path.
  EMIT_NEW="$EMITTER.new.$$"
  rm -f "$EMIT_NEW"
  # Build the emitter — the compiler's WORKHORSE binary — at -O2. It is reused for
  # every emit downstream (oracle build's 53 entries, every `medaka build`, make
  # medaka's own stage B), so an -O2 emitter emits noticeably faster than an -O0
  # one, at the one-time cost of a slower link here. Measured on this box (Debian
  # 13, 12-core/32GB) on 2026-09-05, with the two emitter binaries built from
  # identical source and run directly (`time ./medaka_emitter <runtime> <core>
  # <target> <compiler> <stdlib> > out.ll`):
  #   linking THIS binary: -O0 22.5s → -O2 55.2s (the "+3s once" framing no
  #     longer holds at current codebase size — it's now a real ~33s cost, paid
  #     once per emitter rebuild). 55.2s supersedes a 74.3s reading taken earlier
  #     the same day: two later re-measurements of this same link, same box, same
  #     day, read 52s and 55.2s. Reproduce by timing the link this stage performs:
  #     `time FORCE_EMITTER_REBUILD=1 sh test/build_native_medaka.sh`, which is
  #     also sensitive to which codegen path stage A takes — see "PARALLEL
  #     CODEGEN" above.
  #   emitter re-emitting its OWN driver graph: -O0 23.1s → -O2 15.6s (~32%
  #     faster).
  #   emitting compiler/driver/medaka_cli.mdk: -O0 117.0s → -O2 85.9s (~27%
  #     faster).
  #   oracle build (2-entry subset, `diff_compiler_parse*`, FORCE=1 JOBS=1 sh
  #     test/build_oracles.sh --for 'diff_compiler_parse*'): -O0 17.3s → -O2
  #     16.5s (~5% faster — the per-entry clang/link overhead of two small
  #     oracles dilutes the emitter's own emit-speed win; not re-measured
  #     against the full 53-entry set, which is too slow to run locally per
  #     [L-SHARED-BOX]). EMITTER_OPT overrides.
  # Elapsed seconds are logged for the link on both paths (and for stage B's
  # below), so "which codegen path did this build take, and what did it cost"
  # is answerable from any build log without re-running anything.
  # The emitter's initial GC heap (runtime/medaka_emitter_heap.c says why), a plain
  # object beside the LTO unit like stage B's provenance object. It is a runtime
  # source, so FP_FULL covers it: changing it relinks a warm tree's emitter.
  HEAP_O="$WORK/emitter_heap.o"
  if ! "$CC" -c -O2 $GC_SECTION_CFLAGS $GC_CFLAGS "$ROOT/runtime/medaka_emitter_heap.c" -o "$HEAP_O" 2>"$WORK/heap.err"; then
    echo "FAIL (clang emitter_heap.c): $(cat "$WORK/heap.err")"; exit 1
  fi
  # THE EMITTER'S STAMP: what `medaka mcp` asks a running emitter for, through
  # compiler/driver/emitter_stamp.mdk. A plain object for the reason stage B's
  # provenance object is one. It is FP_FULL, not FP_COMPILER: an edit outside the
  # emitter's closure moves FP_COMPILER without rebuilding the emitter. FP_FULL also
  # keys the build cache, so a cached emitter carries the stamp of its key.
  if sources_moved; then
    echo "stage A: a source changed during this build, so this emitter claims no source and is not cached; run the build again."
    EMITTER_FP=""
    EMITTER_KEY=""
  else
    EMITTER_FP="$FP_FULL"
  fi
  EMITTER_STAMP_C="$WORK/emitter_stamp.c"
  EMITTER_STAMP_O="$WORK/emitter_stamp.o"
  printf 'const char mdk_build_fingerprint_str[] = "%s";\n' "$EMITTER_FP" > "$EMITTER_STAMP_C"
  if ! "$CC" -c -O2 $GC_SECTION_CFLAGS "$EMITTER_STAMP_C" -o "$EMITTER_STAMP_O" 2>"$WORK/emitter_stamp.err"; then
    echo "FAIL (clang emitter_stamp.c): $(cat "$WORK/emitter_stamp.err")"; exit 1
  fi
  LINK_A_T0="$(date +%s)"
  if [ -n "$PCG_BIN" ]; then
    echo "stage A: $PCG_MODE codegen ($MEDAKA_CODEGEN_JOBS jobs, $PCG_BIN) -> $EMITTER ..."
    if ! pcg_link "$EMIT_LL" "$EMIT_NEW" "${EMITTER_OPT:--O2}" "$WORK/emitA-cc.err" "$HEAP_O" "$EMITTER_STAMP_O"; then
      rm -f "$EMIT_NEW"
      echo "FAIL ($PCG_MODE codegen, fresh emitter): $(cat "$WORK/emitA-cc.err")"; exit 1
    fi
  else
    # Say so POSITIVELY. Without this line a plain-path build is indistinguishable
    # in the log from a build of a script that has no parallel path at all, so
    # "which codegen path did this build take" is only answerable from a log when
    # the answer happens to be "thinlto".
    echo "stage A: plain clang ${EMITTER_OPT:--O2} link (parallel codegen disabled or its LLVM tools not found) -> $EMITTER ..."
    if ! "$CC" -pthread "${EMITTER_OPT:--O2}" "$HEAP_O" "$EMITTER_STAMP_O" $GC_SECTION_CFLAGS $GC_CFLAGS "$EMIT_LL" "$RT" "$ROOT"/runtime/vm/*.c "$PROCESS_RT" "$STDIO_RT" $GC_LIBS "$GC_SECTION_LDFLAGS" -lm -o "$EMIT_NEW" 2>"$WORK/emitA-cc.err"; then
      rm -f "$EMIT_NEW"
      echo "FAIL (clang fresh emitter): $(cat "$WORK/emitA-cc.err")"; exit 1
    fi
  fi
  if [ "$PCG_MODE_USED" != "$PCG_MODE" ]; then
    echo "stage A: this emitter emits no \`; mdk-module\` markers (it predates them), so its IR"
    echo "         was NOT partitioned — one ThinLTO module and no partition parallelism, and this"
    echo "         binary is not cached. The emitter this stage just built does emit them, so"
    echo "         stage B and every later build partition normally."
    # NOT cached: the key is chosen before any IR exists, so no cache_get ever asks
    # for a nomark one. Storing it could only evict a servable entry from the eight.
    EMITTER_KEY=""
  fi
  echo "stage A: link done ($PCG_MODE_USED${PCG_PARTS_USED:+, $PCG_PARTS_USED partitions}, $(( $(date +%s) - LINK_A_T0 ))s)."
  if [ -n "$EMITTER_FP" ] && runtime_moved; then
    rm -f "$EMIT_NEW"
    echo "FAIL: a file under runtime/ changed while the emitter was linked, so its stamp would be false; run the build again."; exit 1
  fi
  promote_binary "$EMIT_NEW" "$EMITTER" "$EMITTER_TOOLCHAIN_STAMP" || exit 1
  echo "stage A: rebuilt $EMITTER from current source ($PCG_MODE_USED, $(( $(date +%s) - STAGE_A_T0 ))s for emit + link)."
  build_said "stage A: rebuilt as one program in $(( $(date +%s) - STAGE_A_T0 ))s"
  [ -n "$EMITTER_KEY" ] && cache_put "$EMITTER_KEY" "$EMITTER"
fi
EMITTER_CURRENT=1
}
if [ "$ONE_STAGE" = "1" ]; then
  if [ "$BUILDER_SAME_PASSES" = "1" ]; then
    echo "stage A: not taken — $BUILDER compiles this tree (one stage; MEDAKA_TWO_STAGE=1 for two)."
  else
    echo "stage A: not taken — $BUILDER compiles this tree, and its code generator is an earlier one: one stage stands if both print the same stdlib package (MEDAKA_TWO_STAGE=1 for two)."
    build_said "the builder's code generator is an earlier one"
  fi
else
  stage_a
fi

# ---- ENTRY MODE: one compiler entry instead of the CLI ----------------------------
# test/build_oracles.sh builds the multicall oracle here: a compiler-sized module
# that `medaka build` would hand to one clang.  It links what `medaka build` links
# for an entry (no provenance, package or collector settings of the CLI's own).
if [ -n "${MEDAKA_LINK_ENTRY:-}" ]; then
  case "$MEDAKA_LINK_ENTRY" in /*) _entry="$MEDAKA_LINK_ENTRY" ;; *) _entry="$ROOT/$MEDAKA_LINK_ENTRY" ;; esac
  [ "$OUT" != "$ROOT/medaka" ] || { echo "FAIL: MEDAKA_LINK_ENTRY needs an output path of its own"; exit 1; }
  [ -f "$_entry" ] || { echo "FAIL: no such entry: $_entry"; exit 1; }
  ENTRY_LL="$WORK/entry.ll"
  ENTRY_OPT="${CLI_OPT:--O2}"
  ENTRY_T0="$(date +%s)"
  if ! emit_graph "$ENTRY_LL" "$WORK/emit.err" "$_entry"; then
    echo "FAIL (emitter crashed compiling $_entry):"; cat "$WORK/emit.err"; exit 1
  fi
  trim_unit "$ENTRY_LL"
  [ -s "$ENTRY_LL" ] || { echo "FAIL: empty IR for $_entry"; cat "$WORK/emit.err"; exit 1; }
  ENTRY_T1="$(date +%s)"
  OUT_NEW="$OUT.new.$$"
  rm -f "$OUT_NEW"
  if [ -n "$PCG_BIN" ]; then
    pcg_link "$ENTRY_LL" "$OUT_NEW" "$ENTRY_OPT" "$WORK/cc.err"
  else
    "$CC" -pthread "$ENTRY_OPT" $GC_SECTION_CFLAGS $GC_CFLAGS "$ENTRY_LL" "$RT" "$ROOT"/runtime/vm/*.c "$PROCESS_RT" "$STDIO_RT" $GC_LIBS "$GC_SECTION_LDFLAGS" -lm -o "$OUT_NEW" 2>"$WORK/cc.err"
  fi || { rm -f "$OUT_NEW"; echo "FAIL ($PCG_MODE codegen, $_entry): $(cat "$WORK/cc.err")"; exit 1; }
  mv "$OUT_NEW" "$OUT" || exit 1
  echo "entry: built $OUT ($PCG_MODE_USED${PCG_PARTS_USED:+, $PCG_PARTS_USED partitions}; emit $(( ENTRY_T1 - ENTRY_T0 ))s, link $(( $(date +%s) - ENTRY_T1 ))s)."
  exit 0
fi

# ---- STAGE B (WARM): the (fresh) emitter emits the medaka_cli graph -> ./medaka --
# Unconditional BY DEFAULT (see SKIP_CLI_LINK_IF_FRESH at the top): the hot dev loop
# and every other caller keep relinking exactly as before. The opt-in skip below is
# symmetric with stage A's — same fingerprint helpers, same stamp file pattern, same
# "no stamp = unknown provenance = rebuild" fallback — but it compares FP_COMPILER,
# and also checks the runtime fingerprint for the linked C runtime.
CLI_STAMP_FP=""
CLI_RUNTIME_STAMP_FP=""
if [ -f "$CLI_RUNTIME_STAMP" ]; then
  CLI_RUNTIME_STAMP_FP="$(cat "$CLI_RUNTIME_STAMP" 2>/dev/null)"
fi
if [ "$CLI_STAMP_APPLIES" = "1" ] && [ -f "$CLI_STAMP" ]; then
  CLI_STAMP_FP="$(cat "$CLI_STAMP" 2>/dev/null)"
fi
if [ "$FORCE_EMITTER_REBUILD" != "1" ] && [ "$SKIP_CLI_LINK_IF_FRESH" = "1" ] \
   && [ "$CLI_STAMP_APPLIES" = "1" ] \
   && [ -x "$OUT" ] && [ -n "$CLI_STAMP_FP" ] && [ "$CLI_STAMP_FP" = "$FP_COMPILER" ] \
   && [ -n "$CLI_RUNTIME_STAMP_FP" ] && [ "$CLI_RUNTIME_STAMP_FP" = "$FP_RUNTIME" ] \
   && toolchain_matches "$CLI_TOOLCHAIN_STAMP"; then
  echo "stage B: medaka up-to-date (compiler, runtime and toolchain fingerprints unchanged) — skipping rebuild."
elif [ "$FORCE_EMITTER_REBUILD" != "1" ] && { cache_get "$CLI_KEY" "$OUT" "$CLI_TOOLCHAIN_STAMP" \
    || { [ "$ONE_STAGE" = "1" ] && cache_get "$CLI_KEY_ONE" "$OUT" "$CLI_TOOLCHAIN_STAMP"; }; }; then
  # Reached even with SKIP_CLI_LINK_IF_FRESH unset: a cache hit costs a file copy, so
  # there is nothing for the default "always relink" policy to buy here. The key pins
  # the compiler source, the runtime source, the -O level and the two provenance strings
  # stage B bakes in, so the served binary is the one this link would have produced.
  #
  # FORCE_EMITTER_REBUILD suppresses the hit even so, matching stage A's own guard: a
  # cached ./medaka was emitted by whichever emitter held that key's source, so serving
  # it here would pair a freshly rebuilt emitter with a CLI the OLD one produced —
  # exactly the crossed-arm result [T-EMITTER-BENCH]'s two-rebuild protocol exists to
  # rule out, and the flag's only purpose is to make both stages real.
  echo "stage B: medaka restored from build cache ($CLI_KEY) — skipping the emit and the link."
  build_said "the binary came from the cache"
  # The record of the emission that made it, for this tree's first emission.
  record_restore "$CLI_KEY" || record_restore "$CLI_KEY_ONE" || true
else
  STAGE_B_T0="$(date +%s)"
  CLI_LL="$WORK/medaka_cli.ll"
  CLI_OPT="${CLI_OPT:--O2}"
  PKG_DIR="$WORK/package"
  mkdir -p "$PKG_DIR"
  # The package a one-stage build links first is the last build's. PKG_KEPT says it
  # was emitted from these sources by their own emitter (PKG_KEY: FP_FULL covers the
  # emitter's closure, the stdlib and runtime/), so it is also the one to ship.
  PKG_KEY="$(printf '%s\n' "$FP_FULL" "$ABI_VERSION" "$CLI_OPT" "$FP_TOOLCHAIN" | hash_stream | cut -d' ' -f1)"
  PKG_KEPT=0
  if [ "$ONE_STAGE" = "1" ]; then
    echo "stage B: builder -> medaka_cli.ll ..."
    emit_graph "$CLI_LL" "$WORK/emit.err" "$CLI"
    _one_rc=$?
    case "$_one_rc" in
      0) if cp "$PKG_KEEP_DIR/package.o" "$PKG_DIR/kept.o" 2>/dev/null && [ -s "$PKG_DIR/kept.o" ]; then
           [ "$(cat "$PKG_KEEP_DIR/key" 2>/dev/null)" = "$PKG_KEY" ] && PKG_KEPT=1
         else
           echo "stage B: the kept stdlib package is gone, so this build takes two stages."
           build_said "two stages: the kept package is gone"
           ONE_STAGE=0
         fi ;;
      3) # Sources that are a main commit's passed the required checks, so what the
         # builder refuses there is its own age, not an error in the tree.
         if [ "$BUILDER_FROM_KIN" = "1" ]; then
           # Before this build the tree had no builder and would have taken two stages.
           echo "stage B: the builder taken from another worktree refuses this tree, so this build takes two stages. It said:"
           sed -n '1,12p' "$WORK/emit.err"
           build_said "two stages: the builder taken from a worktree refuses this tree"
           ONE_STAGE=0
         elif [ "$BUILDER_FROM_STORE" = "1" ]; then
           # As with a worktree's: before this build the tree would have taken two.
           echo "stage B: the builder taken from the build cache, of another code generator, refuses this tree, so this build takes two stages. It said:"
           sed -n '1,12p' "$WORK/emit.err"
           build_said "two stages: the builder taken from the cache refuses this tree"
           ONE_STAGE=0
         elif builder_sources_on_main "$ROOT"; then
           echo "stage B: the builder refuses sources that are a main commit's, so it is too old for them and this build takes two stages. It said:"
           sed -n '1,12p' "$WORK/emit.err"
           build_said "two stages: the builder refuses a main commit's sources"
           ONE_STAGE=0
         else
           echo "FAIL: this tree does not compile. The builder, a medaka built from earlier source, says:"
           cat "$WORK/emit.err"
           echo "(If the compiler in this tree would accept it: MEDAKA_TWO_STAGE=1 make medaka.)"
           exit 1
         fi ;;
      *) echo "stage B: the builder could not compile this tree, so this build takes two stages. It said:"
         sed -n '1,12p' "$WORK/emit.err"
         build_said "two stages: the builder could not compile this tree"
         ONE_STAGE=0 ;;
    esac
    if [ "$ONE_STAGE" != "1" ]; then
      cold_start
      # The builder just failed on this tree, or there is no package to link.
      BUILDER_FAILED=1
      stage_a
    fi
  fi
  # See THE CODE GENERATOR IN ONE STAGE: the builder's text of the package, for the
  # comparison after the link.
  BUILDER_PKG_PID=""
  if [ "$ONE_STAGE" = "1" ] && [ "$PKG_KEPT" != "1" ] && codegen_unvouched; then
    ( PKG_WITH="$BUILDER"; pkg_emit > "$PKG_DIR/builder.package" 2>"$PKG_DIR/builder.error" ) &
    BUILDER_PKG_PID=$!
  fi
  if [ "$ONE_STAGE" != "1" ]; then
  echo "stage B: package: emitting the stdlib package beside the CLI emit ..."
  pkg_build "$PKG_DIR" "$CLI_OPT" &
  PKG_PID=$!
  echo "stage B: medaka_emitter -> medaka_cli.ll ..."
  if ! emit_graph "$CLI_LL" "$WORK/emit.err" "$CLI"; then
    echo "FAIL (emitter crashed compiling medaka_cli.mdk):"; cat "$WORK/emit.err"; exit 1
  fi
  fi
  trim_unit "$CLI_LL"
  [ -s "$CLI_LL" ] || { echo "FAIL: empty IR for medaka_cli.mdk"; cat "$WORK/emit.err"; exit 1; }

  # `medaka run`/`test`/`check` run the CLI's tree-walk interpreter, which is
  # noticeably faster at -O2, so -O2 is the default here (matching the emitter),
  # even though clang linking the CLI itself at -O2 is a real one-time cost, not
  # the old "+~4s" estimate: measured on this box (Debian 13, 12-core/32GB) on
  # 2026-09-05, `clang` linking the SAME emitted medaka_cli IR: CLI_OPT=-O0
  # 6.8s → CLI_OPT=-O2 94.6s. Interpreter speed itself, measured the same day
  # with `MEDAKA_STRICT=1 time ./medaka test stdlib/list.mdk`: CLI_OPT=-O0
  # 4.78s → CLI_OPT=-O2 2.44s — about 2x faster, at current stdlib/interpreter
  # size. For build-heavy loops where the CLI's own extra link time dominates
  # instead, opt out with CLI_OPT=-O0. (The 94.6s figure is the PLAIN -O2 link;
  # the ThinLTO path this stage now takes by default cuts that to ~29s cold and
  # ~8s when the source has not changed since the last build. It does NOT cut the
  # link after a source edit — see "PARALLEL CODEGEN" above.)
  # (The EMITTER, by contrast, is always -O2 — it's the reused workhorse; see stage A.)
  CLI_OPT="${CLI_OPT:--O2}"
  # STALENESS STAMP (issue #89): stamp the COMPILER-source fingerprint into ./medaka
  # so the CLI can warn when it is run against a NEWER compiler/ than it was built
  # from.  It reaches the binary through the provenance object below — never the
  # emitter IR, which is produced before any clang runs — so it is fixpoint/seed-safe.
  # We stamp FP_COMPILER (compiler/**.mdk + stdlib/**.mdk), NOT FP_FULL: the driver's
  # `liveSourceFingerprint` (compiler/driver/staleness_guard.mdk) recomputes the SAME
  # file set as a hash at runtime and hard-fails a mismatch under MEDAKA_STRICT,
  # so the baked value must stay byte-for-byte identical to that live computation.
  # FP_FULL (which additionally folds in runtime/*.c for the emitter-rebuild
  # trigger, issue #182) is written to .medaka_emitter.srcstamp below, a
  # DIFFERENT consumer.
  # Empty on paths that never set it (returns "" → the check silently skips).
  # $OUT.new.$$ is staged NEXT TO $OUT (never under $WORK — see the stage-A EMIT_NEW
  # comment above for why: cross-device mv is not atomic) so two concurrent `make
  # medaka` invocations in this worktree (issue #1141) each build a private, complete
  # binary and only the final `mv` (a same-filesystem rename, atomic) touches the
  # shared path — neither process can ever observe (or leave behind) a
  # partially-written $OUT, only last-writer-wins on which COMPLETE build stuck.
  OUT_NEW="$OUT.new.$$"
  rm -f "$OUT_NEW"
  # PROVENANCE OBJECT: the stamps live in their OWN translation unit, built
  # here and linked into ./medaka alone. runtime/medaka_rt.c declares them weak and
  # empty (the heap size weak 0), so every other consumer of that file — stage A,
  # bootstrap_from_seed.sh, selfcompile_fixpoint.sh, runtime_object.mdk's rt.o for user
  # builds — links no provenance object and reads "" / 0, the contract those paths
  # already had.
  #
  # It is compiled WITHOUT -flto for the reason the whole codegen path exists: these
  # stamps change on every compiler edit, and anything inside the LTO unit
  # that changes puts a fresh ThinLTO cache key on every partition importing it.
  # medaka_rt.c stays in the LTO unit (taking it out cost ~7.7% of interpreter
  # runtime); only this generated file leaves. See "PARALLEL CODEGEN" above.
  # The fourth line is the compiler-only GC heap pre-expansion (runtime/medaka_rt.c
  # mdk_gc_init). 128 MiB: measured on this box, the trivial `check` and parser.mdk
  # `check` CPU drop ~20-30% at 128M-256M, while 16M-32M leave most of it behind.
  # ./medaka_emitter links the same value from runtime/medaka_emitter_heap.c;
  # user programs stay at the weak 0. The fifth line brings in ./medaka's
  # collector settings (runtime/medaka_cli_gc.c), which nothing else links; it
  # reads gc.h, hence $GC_CFLAGS, the same libgc the link below takes.
  # A binary emitted while its sources moved matches no tree, so it carries a digest
  # no tree has: an empty stamp would switch its staleness warning off.
  if sources_moved; then
    echo "stage B: a source changed during this build, so ./medaka will report itself stale and is not cached; run the build again."
    CLI_FP="$(printf 'moved %s\n' "$FP_COMPILER" | hash_stream | cut -d' ' -f1)"
    CLI_KEY=""
  fi
  # The sixth is what this binary answers as the emitter (runtime/medaka_cli_gc.c):
  # FP_FULL, the digest ./medaka_emitter's stamp is compared with. Empty when a source
  # moved, as stage A leaves it.
  CLI_EMITTER_FP="$FP_FULL"
  [ "$CLI_FP" = "$FP_COMPILER" ] || CLI_EMITTER_FP=""
  if ! provenance_object "$CLI_EMITTER_FP"; then
    rm -f "$OUT_NEW"
    echo "FAIL (clang provenance.c): $(cat "$WORK/prov.err")"; exit 1
  fi
  # $PROV_O is pcg_link's trailing arg, which it threads to the final clang, so it
  # reaches the link identically on both paths.
  if [ "$ONE_STAGE" = "1" ]; then
    PKG_O="$PKG_DIR/kept.o"
    if [ "$PKG_KEPT" = "1" ]; then
      echo "stage B: package: kept (the emitter's sources and the stdlib are those it was emitted from)."
    else
      echo "stage B: package: linking the last build's; the new binary emits this tree's below."
    fi
  else
  if ! wait "$PKG_PID"; then
    rm -f "$OUT_NEW"
    echo "FAIL (stdlib package): $(cat "$PKG_DIR/error" 2>/dev/null)"; exit 1
  fi
  PKG_O="$PKG_DIR/package.o"
  echo "stage B: package: $(cat "$PKG_DIR/summary")."
  fi
  LINK_B_T0="$(date +%s)"
  if [ -n "$PCG_BIN" ]; then
    echo "stage B: $PCG_MODE codegen ($MEDAKA_CODEGEN_JOBS jobs, $PCG_BIN) -> $OUT ..."
    if ! cli_link "$CLI_LL" "$OUT_NEW" "$CLI_OPT" "$WORK/cc.err" "$PROV_O" "$PKG_O" "$PKG_LDFLAG"; then
      rm -f "$OUT_NEW"
      if [ "$ONE_STAGE" = "1" ] && [ "$BUILDER_FROM_STORE" = "1" ]; then
        # Its code generator names a runtime this tree does not have, or the fault is
        # the tree's own: two stages say which, as they did before there was a builder.
        echo "stage B: what the builder taken from the build cache printed does not link here, so this build starts again with two stages. The link said:"
        sed -n '1,12p' "$WORK/cc.err"
        rm -rf "$WORK"
        build_said "started again with two stages after $(( $(date +%s) - BUILD_T0 ))s: what the builder taken from the cache printed does not link"
        exec env MEDAKA_TWO_STAGE=1 MEDAKA_BUILD_STARTED="$BUILD_T0" MEDAKA_BUILD_SAID="$BUILD_SAID" sh "$ROOT/test/build_native_medaka.sh"
      fi
      echo "FAIL ($PCG_MODE codegen, medaka): $(cat "$WORK/cc.err")"; exit 1
    fi
  else
    echo "stage B: plain clang(medaka_cli.ll, $CLI_OPT) link (parallel codegen disabled or its LLVM tools not found) -> $OUT ..."
    if ! "$CC" -pthread "$CLI_OPT" "$PROV_O" "$PKG_O" "$PKG_LDFLAG" $GC_SECTION_CFLAGS $GC_CFLAGS "$CLI_LL" "$RT" "$ROOT"/runtime/vm/*.c "$PROCESS_RT" "$STDIO_RT" $GC_LIBS "$GC_SECTION_LDFLAGS" -lm -o "$OUT_NEW" 2>"$WORK/cc.err"; then
      rm -f "$OUT_NEW"
      echo "FAIL (clang medaka): $(cat "$WORK/cc.err")"; exit 1
    fi
  fi
  if [ "$PCG_MODE_USED" != "$PCG_MODE" ]; then
    echo "stage B: emitter IR carries no \`; mdk-module\` markers — un-partitioned, not cached."
    CLI_KEY=""
  fi
  echo "stage B: link done ($PCG_MODE_USED${PCG_PARTS_USED:+, $PCG_PARTS_USED partitions}, $(( $(date +%s) - LINK_B_T0 ))s)."
  # The package must be the work of this tree's emitter, which until now did not
  # exist: the binary just linked is it. When its package differs from the one it
  # was linked with, it is linked again with its own, from the caches of the first.
  if [ "$ONE_STAGE" = "1" ] && [ "$PKG_KEPT" != "1" ]; then
    # The binary's other job after a link is the stdlib's interface files (see the
    # end of the script). The two read the same sources and write different files,
    # so they run side by side.
    iface_begin "$OUT_NEW"
    PKG_WITH="$OUT_NEW"
    pkg_build "$PKG_DIR" "$CLI_OPT"
    _pb_rc=$?
    # See THE CODE GENERATOR IN ONE STAGE. The emitter is the binary this build linked.
    if [ "$_pb_rc" = 2 ]; then
      echo "stage B: package: the builder, whose code generator is not this tree's, prints other IR for it than this tree's emitter, so this build starts again with two stages."
      iface_drop
      rm -f "$OUT_NEW"
      rm -rf "$WORK"
      build_said "started again with two stages after $(( $(date +%s) - BUILD_T0 ))s: the builder prints another stdlib package"
      exec env MEDAKA_TWO_STAGE=1 MEDAKA_BUILD_STARTED="$BUILD_T0" MEDAKA_BUILD_SAID="$BUILD_SAID" sh "$ROOT/test/build_native_medaka.sh"
    fi
    if [ "$_pb_rc" != 0 ]; then
      iface_drop
      rm -f "$OUT_NEW"
      echo "FAIL (stdlib package, emitted by the new binary): $(cat "$PKG_DIR/error" 2>/dev/null)"; exit 1
    fi
    PKG_WITH=""
    echo "stage B: package: $(cat "$PKG_DIR/summary")."
    [ -z "$BUILDER_PKG_PID" ] \
      || echo "stage B: package: the builder, whose code generator is not this tree's, prints the same IR for it as this tree's emitter, so one stage stands."
    if cmp -s "$PKG_DIR/package.o" "$PKG_O"; then
      echo "stage B: package: the same object as the one linked."
    else
      PKG_O="$PKG_DIR/package.o"
      LINK_B_T0="$(date +%s)"
      echo "stage B: package: it differs from the one linked, so linking again with it ..."
      # The files are then written by the binary that is kept.
      iface_drop
      rm -f "$OUT_NEW"
      if ! cli_link "$CLI_LL" "$OUT_NEW" "$CLI_OPT" "$WORK/cc.err" "$PROV_O" "$PKG_O" "$PKG_LDFLAG"; then
        rm -f "$OUT_NEW"
        echo "FAIL ($PCG_MODE codegen, medaka, second link): $(cat "$WORK/cc.err")"; exit 1
      fi
      echo "stage B: second link done ($(( $(date +%s) - LINK_B_T0 ))s)."
    fi
  fi
  if [ "$CLI_FP" = "$FP_COMPILER" ] && runtime_moved; then
    rm -f "$OUT_NEW"
    echo "FAIL: a file under runtime/ changed while ./medaka was linked, so its stamps would be false; run the build again."; exit 1
  fi
  if [ "$CLI_STAMP_APPLIES" = "1" ]; then
    promote_binary "$OUT_NEW" "$OUT" "$CLI_TOOLCHAIN_STAMP" || exit 1
  else
    mv "$OUT_NEW" "$OUT" || exit 1
  fi
  echo "stage B: built $OUT ($PCG_MODE_USED, $(( $(date +%s) - STAGE_B_T0 ))s for emit + link)."
  if [ "$ONE_STAGE" = "1" ]; then
    build_said "one stage"
    rm -f "$BUILDER_UNTRIED"
  fi
  build_said "stage B: $(( $(date +%s) - STAGE_B_T0 ))s for emit + link"
  BUILD_LINKED_T="$(date +%s)"
  if [ -n "$CLI_KEY" ]; then
    # A one-stage binary is shared under the code generator that printed it, which
    # the key names as this tree's: one a builder with other passes printed stays
    # in its tree.
    if [ "$ONE_STAGE" != "1" ]; then cache_put "$CLI_KEY" "$OUT"; record_store "$CLI_KEY"
    elif [ "$BUILDER_SAME_PASSES" = "1" ]; then cache_put "$CLI_KEY_ONE" "$OUT"; record_store "$CLI_KEY_ONE"; fi
  fi
  # Keep the package for the next one-stage link, under its key only when this
  # tree's emitter made it from sources that did not move.
  if [ "$CLI_STAMP_APPLIES" = "1" ] && [ -s "$PKG_O" ]; then
    mkdir -p "$PKG_KEEP_DIR" && rm -f "$PKG_KEEP_DIR/key" "$PKG_KEEP_RUNTIME" \
      && cp "$PKG_O" "$PKG_KEEP_DIR/package.o.new.$$" && mv "$PKG_KEEP_DIR/package.o.new.$$" "$PKG_KEEP_DIR/package.o" \
      && if [ "$CLI_FP" = "$FP_COMPILER" ] && { [ "$ONE_STAGE" = "1" ] || [ "$EMITTER_FP" = "$FP_FULL" ]; }; then
           printf '%s\n' "$PKG_KEY" > "$PKG_KEEP_DIR/key"
           printf '%s\n' "$FP_RUNTIME" > "$PKG_KEEP_RUNTIME"
         fi
  fi
fi

# One stage: ./medaka is this tree's emitter too. Linked under that name unless the
# file there already is this tree's (an edit outside the emitter's closure leaves it).
# The same after the seed's emitter compiled it (see THE SEED'S EMITTER).
if { [ "$ONE_STAGE" = "1" ] || [ "$SEED_STAGE" = "1" ]; } && [ "$EMITTER_CURRENT" != "1" ]; then
  if ! grep -q MEDAKA_EMITTER_MODE "$OUT" 2>/dev/null; then
    echo "FAIL: $OUT cannot run as the emitter, and $EMITTER is not this tree's; run MEDAKA_TWO_STAGE=1 make medaka."; exit 1
  fi
  EMIT_NEW="$EMITTER.new.$$"
  rm -f "$EMIT_NEW"
  ln "$OUT" "$EMIT_NEW" 2>/dev/null || cp "$OUT" "$EMIT_NEW" || exit 1
  promote_binary "$EMIT_NEW" "$EMITTER" "$EMITTER_TOOLCHAIN_STAMP" || exit 1
  # It answers as the emitter with the digest baked beside its own, which is empty
  # when a source moved during the build that linked it.
  EMITTER_FP="$FP_FULL"
  [ "$CLI_FP" = "$FP_COMPILER" ] || EMITTER_FP=""
  echo "stage B: $EMITTER is now $OUT under the emitter's name."
fi

# Re-derive the .mdki, .mdke and .mdkd files of every
# stdlib module, on every stage-B path (skip, cache hit, real link): all are functions of
# their sources, so a stale file must not survive a build. Runs before the stamps so a
# failed write leaves no stamp vouching for the build. Only the binary at $ROOT/medaka
# resolves $ROOT/stdlib as its root; no file matches a *.mdk glob, so the source
# fingerprints are unaffected. `--stdlib` is the one list of the modules (core first, in
# one call so the others share their checking); a module that fails leaves no file and
# fails the build, its diagnostic naming it.
#
# The write is skipped when it would rewrite what is there (iface_fresh,
# test/lib/interface_stamp.sh): a binary made as this one (iface_maker) wrote the
# files from these sources and nothing below stdlib/ changed since. Otherwise
# iface_make takes the set from the build cache when such a binary's is there, and
# writes it when not.
#
# A one-stage build that linked began that with the linked binary, beside its
# package emit (iface_begin): then it is waited for here, and $OUT is that binary.
IFACE_SOURCES=""
[ "${CLI_FP:-}" = "$FP_COMPILER" ] && IFACE_SOURCES="$FP_COMPILER"
IFACE_RAN=0
if [ -n "$IFACE_PID" ]; then
  IFACE_RAN=1
  wait "$IFACE_PID" || IFACE_RAN=2
elif [ "$CLI_STAMP_APPLIES" = "1" ] && ! iface_fresh "$IFACE_STAMP" "$ROOT/stdlib" "$(iface_maker "$OUT")" "$IFACE_SOURCES"; then
  IFACE_RAN=1
  rm -f "$IFACE_STAMP"
  iface_make "$OUT" "$IFACE_SOURCES" "$WORK/iface.out" || IFACE_RAN=2
elif [ "$CLI_STAMP_APPLIES" = "1" ] && [ -n "${LINK_B_T0:-}" ]; then
  # Said only by a build that linked: the binary is new and the files are not.
  echo "stdlib interface files: kept (a binary made as this one wrote them from these sources)."
fi
if [ "$IFACE_RAN" = "2" ]; then
  echo "FAIL: '$OUT interface write --stdlib' failed, so some stdlib interface files (.mdki, .mdke, .mdkd) are not fresh:"
  cat "$WORK/iface.out"; exit 1
fi
if [ "$IFACE_RAN" = "1" ]; then
  iface_stamp "$IFACE_STAMP" "$ROOT/stdlib" "$(iface_maker "$OUT")" "$IFACE_SOURCES"
  echo "stdlib interface files: $(cat "$WORK/iface.out.how" 2>/dev/null)."
fi

# Record WHICH SOURCE this emitter was built from — FP_FULL (compiler + runtime), so
# a later medaka_rt.c change re-triggers stage A (issue #182). Correct on every path
# that got here: stage A rebuilt it, or its stamp already matched. EMITTER_FP is empty
# for a binary that carries no stamp (a source moved, or stage B reseeded), and an empty
# record makes the next build replace it. Written last, so a failed
# build never leaves a stamp claiming a provenance the binary does not have.
# Staged + renamed the same way as $EMITTER/$OUT above: two concurrent builds must
# not be able to interleave partial writes into $SRC_STAMP either.
STAMP_NEW="$SRC_STAMP.new.$$"
printf '%s\n' "$EMITTER_FP" > "$STAMP_NEW"
mv "$STAMP_NEW" "$SRC_STAMP"
stamp_toolchain "$EMITTER_TOOLCHAIN_STAMP"

# ...and the same for the CLI, recording FP_COMPILER — the value stage B bakes in.
# Written on both stage-B paths: after a real link it records the fresh provenance,
# and after a skip it re-writes the value the skip already proved equal, so the two
# paths converge on the same file content. Gated on the default output path (see
# CLI_STAMP above): a build that linked somewhere else must not vouch for $ROOT/medaka.
if [ "$CLI_STAMP_APPLIES" = "1" ]; then
  CLI_STAMP_NEW="$CLI_STAMP.new.$$"
  printf '%s\n' "$CLI_FP" > "$CLI_STAMP_NEW"
  mv "$CLI_STAMP_NEW" "$CLI_STAMP"
  mkdir -p "$(dirname "$CLI_RUNTIME_STAMP")"
  CLI_RUNTIME_STAMP_NEW="$CLI_RUNTIME_STAMP.new.$$"
  printf '%s\n' "$FP_RUNTIME" > "$CLI_RUNTIME_STAMP_NEW"
  mv "$CLI_RUNTIME_STAMP_NEW" "$CLI_RUNTIME_STAMP"
  stamp_toolchain "$CLI_TOOLCHAIN_STAMP"
fi

# A two-stage build leaves its ./medaka as the builder of the one-stage builds after
# it (see ONE STAGE). Nothing else replaces the builder. CI keeps none: its builds
# are all two-stage.
if [ "$ONE_STAGE" != "1" ] && [ -z "${CI:-}" ] && [ "$CLI_STAMP_APPLIES" = "1" ] && [ -z "${MEDAKA_LINK_ENTRY:-}" ] \
   && [ "$CLI_FP" = "$FP_COMPILER" ] \
   && grep -q MEDAKA_EMITTER_MODE "$OUT" 2>/dev/null; then
  mkdir -p "$BUILDER_DIR" \
    && rm -f "$BUILDER_STAMP" "$BUILDER_BACKEND_STAMP" "$BUILDER_GENERATION_STAMP" "$BUILDER_SOURCES_STAMP" "$BUILDER_UNTRIED" \
    && cp "$OUT" "$BUILDER.new.$$" && mv "$BUILDER.new.$$" "$BUILDER" \
    && printf '%s\n' "$FP_BACKEND" > "$BUILDER_BACKEND_STAMP" \
    && printf '%s\n' "$BUILDER_GENERATION" > "$BUILDER_GENERATION_STAMP" \
    && printf '%s\n' "$FP_CODEGEN" > "$BUILDER_STAMP" \
    && echo "builder: $OUT is kept as the builder of the one-stage builds after this one."
  # ...and of other trees with this code generator, when its sources are main's
  # (see BUILDER_KEY).
  # Asked at the start as well, beside the fingerprints of what this build compiled:
  # a checkout during the link must not make an edited tree's builder main's.
  if [ "$SOURCES_ON_MAIN" = "1" ] && builder_sources_on_main "$ROOT"; then
    [ ! -s "$BUILDER_STAMP" ] || builder_main_stamp
    builder_put
  fi
fi

# probe_env_keep: what `medaka test` hands the builder when it emits the probe of
# a test of a module of this tree (compiler/driver/builder_probe.mdk, `builderProbe`):
# the environment builder_emit gives it for the compiler's own units, so that the
# unit this build made of a module is the one such a probe is linked from. Without
# units or a builder there is none, and a probe is built whole by this tree's own
# emitter. So it is while the builder's code generator is not this tree's
# (BUILDER_STAMP): a tree that edits the backend or the runtime runs its tests
# through what it edited.
probe_env_keep() {
  if [ "$UNITS" = "1" ] && [ -n "$UNIT_STORE" ] && [ -f "$BUILDER" ] \
     && [ "$(cat "$BUILDER_STAMP" 2>/dev/null)" = "$FP_CODEGEN" ]; then
    {
      printf 'MEDAKA_MODULE_STORE=%s\n' "${MEDAKA_MODULE_STORE-$MODULE_STORE_SHARED}"
      printf 'MEDAKA_STORE_CUTOFF=%s\n' "$STORE_CUTOFF"
      printf 'MEDAKA_UNIT_STORE=%s\n' "$UNIT_STORE"
      printf 'MEDAKA_UNIT_COMPILER=\n'
      printf 'MEDAKA_UNIT_JOBS=%s\n' "$MEDAKA_UNIT_JOBS"
      printf 'MEDAKA_UNIT_BASE=%s\n' "$UNIT_BASE"
      printf 'MEDAKA_CORE_LINT=%s\n' "${MEDAKA_CORE_LINT:-0}"
      printf 'MEDAKA_EMIT_AUDIT=%s\n' "${MEDAKA_EMIT_AUDIT:-0}"
      printf 'MEDAKA_EMITTER_MODE=1\n'
    } > "$BUILDER_DIR/probe.env.new.$$" 2>/dev/null \
      && mv -f "$BUILDER_DIR/probe.env.new.$$" "$BUILDER_DIR/probe.env"
  else
    rm -f "$BUILDER_DIR/probe.env"
  fi
}

pcg_evict_objects
pair_keep
probe_env_keep
[ "$ONE_STAGE" = "1" ] && module_store_evict
[ "$UNITS" = "1" ] && unit_store_evict

[ -z "${BUILD_LINKED_T:-}" ] || build_said "$(( $(date +%s) - BUILD_LINKED_T ))s after the link"
build_line
echo
echo "BUILT $OUT"
if [ "$(cd "$(dirname "$OUT")" && pwd)" != "$ROOT" ]; then
  echo "'medaka build' looks for medaka_emitter beside the binary; for $OUT, export MEDAKA_EMITTER=$EMITTER"
fi
