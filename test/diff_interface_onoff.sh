#!/bin/sh
# shell-because: instrumentation - two processes of one binary under different environments over a corpus
# diff_interface_onoff.sh - the shipped prelude interface (stdlib/core.mdki) must
# not change what `check` says. One binary, one tree; arm a sets
# MEDAKA_NO_INTERFACE=1 (typecheck the prelude), arm b loads the interface.
# `check` and `check --json` are compared on exit code, stdout and stderr, byte
# for byte, over the five rejected-program corpora plus a 400-entry sample of
# the rest of test/*.mdk (ONOFF_TIER=full, nightly), or over a seeded sample of
# each (ONOFF_TIER=merge, the default). Every positive control and fallback row
# below runs in both tiers. The sample is derived at run time (LC_ALL=C sort,
# seeded stride) so no committed list enrols this gate in every corpus directory.
#
# Positive control first: a comparison between two arms that both skip the
# interface passes vacuously, so the gate FAILS unless the on arm demonstrably
# loads it (`interface verify` says fresh, and hello's typecheck.module count is
# one below the off arm's). That also covers `make medaka` leaving a fresh
# stdlib/core.mdki at the repo root.
#
# The stdlib/core.mdke half (the tree arm: `run`, `build`, `test`, `repl`,
# `check-policy`, `manifest`) follows the check-family half, with its own
# positive control (`run hello` typechecks one module fewer) and the fallback
# rows: an altered, truncated, foreign-version, missing or disabled core.mdke in
# a scratch MEDAKA_ROOT, and a stale or incomplete core.mdki beside a fresh
# core.mdke, must give the disabled arm's output plus at most one stale notice.
#
# The stdlib module files (stdlib/<m>.mdki) are served by `check` as well, and
# have their own positive control (startup4 typechecks one module on the on arm
# and seventeen on the off arm, which also checks core) and fallback rows: in a
# scratch root a program over two stdlib modules, one importing the other, must
# give the disabled arm's stdout and exit code plus at most the one stale notice
# line (core's own line precedes it when the prelude text moved), with the
# typecheck.module count each row states, for `check` and `check --json`, and
# under MEDAKA_STRICT exit 1 on the notice.
#
# Env: JOBS (parallelism, default 8), SEED (sample seed, default 20261022),
# ONOFF_TIER (merge or full), EWANT and TWANT (see the tree arm).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
M="$ROOT/medaka"
JOBS="${JOBS:-8}"
SEED="${SEED:-20261022}"
# Entries compared: CWANT of the five corpora, WANT of the rest of test/, EWANT
# engines programs and TWANT *_test.mdk files.
ONOFF_TIER="${ONOFF_TIER:-merge}"
case "$ONOFF_TIER" in
  merge) CWANT=60; WANT=40; EWANT="${EWANT:-15}"; TWANT="${TWANT:-1}" ;;
  full) CWANT=1000000; WANT=400; EWANT="${EWANT:-60}"; TWANT="${TWANT:-4}" ;;
  *) echo "FAIL: ONOFF_TIER='$ONOFF_TIER' is neither merge nor full"; exit 1 ;;
esac
unset MEDAKA_STRICT MEDAKA_EMITTER MEDAKA_PRELUDE_OBJ MEDAKA_NO_INTERFACE MEDAKA_STAGE_COUNTS MEDAKA_VM_LINK MEDAKA_VM_LINK_REPORT 2>/dev/null || true
export MEDAKA_ROOT="$ROOT"

fail() { echo "FAIL: $*"; exit 1; }

[ -x "$M" ] || fail "$M is not built"
[ -f "$ROOT/stdlib/core.mdki" ] || fail "interface not loaded: $ROOT/stdlib/core.mdki is missing"
V=$(timeout 120 "$M" interface verify "$ROOT/stdlib/core.mdk" 2>&1)
[ "$V" = fresh ] || fail "interface not loaded: interface verify said '$V', not 'fresh'"

HELLO="$ROOT/test/stage_count_fixtures/hello.mdk"
count() {
  env "$1" MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" check "$HELLO" 2>&1 | awk -F'\t' '$2 == "typecheck.module" { print $3 }'
}
CON=$(count MEDAKA_ON=1)
COFF=$(count MEDAKA_NO_INTERFACE=1)
case "$CON$COFF" in
  ''|*[!0-9]*) fail "interface not loaded: no typecheck.module counts (on='$CON' off='$COFF')" ;;
esac
[ $((CON + 1)) -eq "$COFF" ] || fail "interface not loaded: typecheck.module on=$CON off=$COFF, want off = on + 1"

# The module files (stdlib/<m>.mdki) are served too. A comparison where neither
# arm reads them passes vacuously, so the gate FAILS unless startup4 (fifteen
# stdlib modules, all fresh) typechecks one module on the on arm and sixteen on
# the off arm (fifteen modules plus core, which the off arm checks as well), and
# hello one and two.
STARTUP4="$ROOT/test/stage_count_fixtures/startup4.mdk"
for m in string io list path fs array u8 bytes regex json map seq; do
  V=$(timeout 120 "$M" interface verify "$ROOT/stdlib/$m.mdk" 2>&1)
  [ "$V" = fresh ] || fail "module interfaces not loaded: interface verify of stdlib/$m.mdk said '$V', not 'fresh' (rebuild with make medaka)"
done
mcount() {
  env "$1" MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" check "$2" 2>&1 | awk -F'\t' '$2 == "typecheck.module" { print $3 }'
}
S4ON=$(mcount MEDAKA_ON=1 "$STARTUP4")
S4OFF=$(mcount MEDAKA_NO_INTERFACE=1 "$STARTUP4")
[ "$S4ON" = 1 ] || fail "module interfaces not loaded: check startup4 typecheck.module on='$S4ON', want 1"
[ "$S4OFF" = 18 ] || fail "module interfaces not loaded: check startup4 typecheck.module off='$S4OFF', want 18"
[ "$CON" = 1 ] || fail "interface not loaded: check hello typecheck.module on='$CON', want 1"
[ "$COFF" = 2 ] || fail "interface not loaded: check hello typecheck.module off='$COFF', want 2"
S4ERR=$(env MEDAKA_ON=1 timeout 120 "$M" check "$STARTUP4" 2>&1 >/dev/null)
[ -z "$S4ERR" ] || fail "check startup4 with fresh module files printed on stderr: $S4ERR"
echo "module files positive control: check startup4 typecheck.module on=$S4ON off=$S4OFF, check hello on=$CON off=$COFF, stderr empty"

vmcount() {
  env "$1" MEDAKA_VM_LINK=require MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" run --engine vm "$STARTUP4" 2>&1 >/dev/null | awk -F'\t' '$2 == "typecheck.module" { print $3 }'
}
VMON=$(vmcount MEDAKA_ON=1)
VMOFF=$(vmcount MEDAKA_NO_INTERFACE=1)
[ "$VMON" = 1 ] || fail "VM module interfaces not loaded: startup4 typecheck.module on='$VMON', want 1"
[ "$VMOFF" = 18 ] || fail "VM module interfaces not disabled: startup4 typecheck.module off='$VMOFF', want 18"
echo "module files positive control: VM startup4 typecheck.module on=$VMON off=$VMOFF"

# The parse half of the seed (stdlib/core.mdkd): the on arm neither parses the
# prelude for its declarations nor desugars it, so its parse.prescan and
# desugar rows sit two below the off arm's (1/1 against 3/3 for hello).
stagecount() {
  env "$1" MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" check "$HELLO" 2>&1 | awk -F'\t' -v s="$2" '$2 == s { print $3 }'
}
for st in parse.prescan desugar; do
  SON=$(stagecount MEDAKA_ON=1 "$st")
  SOFF=$(stagecount MEDAKA_NO_INTERFACE=1 "$st")
  case "$SON$SOFF" in
    ''|*[!0-9]*) fail "decls seed not loaded: no $st counts (on='$SON' off='$SOFF')" ;;
  esac
  [ $((SON + 2)) -eq "$SOFF" ] || fail "decls seed not loaded: check hello $st on=$SON off=$SOFF, want off = on + 2"
done

OUT=$(mktemp -d "${TMPDIR:-/tmp}/onoff.XXXXXX") || fail "mktemp"
trap 'rm -rf "$OUT"' EXIT

# sample WANT: seeded stride sample of the sorted lines on stdin.
sample() {
  awk -v want="$1" -v seed="$SEED" '
    { line[NR] = $0 }
    END {
      stride = int(NR / want); if (stride < 1) stride = 1
      off = seed % stride
      n = 0
      for (i = 1 + off; i <= NR && n < want; i += stride) { print line[i]; n++ }
    }'
}

LIST="$OUT/entries"
: > "$LIST"
for c in test/error_quality_fixtures test/check_json_fixtures test/typecheck_error_fixtures test/must_fail_fixtures; do
  find "$ROOT/$c" -name '*.mdk' -type f | LC_ALL=C sort >> "$LIST"
done
for e in "$ROOT"/test/run_check_agreement_fixtures/*.expected; do
  if head -n 1 "$e" | grep -q '^REJECT'; then
    echo "${e%.expected}.mdk" >> "$LIST"
  fi
done
sample "$CWANT" < "$LIST" > "$OUT/five"
mv "$OUT/five" "$LIST"
NFIVE=$(wc -l < "$LIST")
find "$ROOT/test" -name '*.mdk' -type f \
  | grep -v -E '/test/(error_quality_fixtures|check_json_fixtures|typecheck_error_fixtures|must_fail_fixtures|run_check_agreement_fixtures)/' \
  | grep -v '_test\.mdk$' | LC_ALL=C sort > "$OUT/rest"
sample "$WANT" < "$OUT/rest" >> "$LIST"
N=$(wc -l < "$LIST")

cat > "$OUT/one.sh" <<'EOS'
#!/bin/sh
arm="$1"; entry="$2"; pre="$3"
cd "$(dirname "$entry")" || exit 99
if [ "$arm" = a ]; then export MEDAKA_NO_INTERFACE=1; fi
timeout 120 "$M" check "$entry" > "$pre.out" 2> "$pre.err"
echo $? > "$pre.code"
timeout 120 "$M" check --json "$entry" > "$pre.json" 2> "$pre.jerr"
echo $? > "$pre.jcode"
EOS
export M
n=0
: > "$OUT/jobs"
while IFS= read -r e; do
  n=$((n + 1))
  printf '%s %s %s\n' a "$e" "$OUT/a.$n" >> "$OUT/jobs"
  printf '%s %s %s\n' b "$e" "$OUT/b.$n" >> "$OUT/jobs"
done < "$LIST"
xargs -P "$JOBS" -L 1 sh "$OUT/one.sh" < "$OUT/jobs"

bad=0; rej=0; i=0
: > "$OUT/DIFFS"
while [ "$i" -lt "$n" ]; do
  i=$((i + 1))
  for arm in a b; do
    for code in code jcode; do
      [ "$(cat "$OUT/$arm.$i.$code" 2>/dev/null)" != 124 ] || fail "TIMEOUT arm $arm check $code $(sed -n "${i}p" "$LIST")"
    done
  done
  same=1
  for k in code out err json jerr jcode; do
    if [ -f "$OUT/a.$i.$k" ] && [ -f "$OUT/b.$i.$k" ]; then
      cmp -s "$OUT/a.$i.$k" "$OUT/b.$i.$k" || same=0
    else
      same=0
    fi
  done
  [ "$(cat "$OUT/a.$i.code" 2>/dev/null)" != 0 ] && rej=$((rej + 1))
  if [ "$same" = 0 ]; then
    bad=$((bad + 1))
    echo "$i $(sed -n "${i}p" "$LIST")" >> "$OUT/DIFFS"
  fi
done
echo "on/off ($ONOFF_TIER tier): $N entries ($NFIVE in the five corpora), $rej rejected (off exit /= 0), $bad differ"
if [ "$bad" -ne 0 ]; then
  head -20 "$OUT/DIFFS"
  fail "parity differences between interface on and off"
fi
[ "$rej" -gt 0 ] || fail "no rejected entries; the corpora were not found"

# ---------------------------------------------------------------------------
# The tree arm: stdlib/core.mdke seeds the elaborated prelude into `run`,
# `build`, `test`, `repl`, `check-policy` and `manifest`. Arm a is
# MEDAKA_NO_INTERFACE=1, arm b loads the files (with MEDAKA_STRICT=1 on arm b
# only, so a stale file fails loudly rather than falling back to arm a's path).
# Env: EWANT (engines entries), TWANT (sampled *_test.mdk); defaults by ONOFF_TIER.
# A sampled *_test.mdk is one that provisions no oracle or toolchain of its own:
# a test that builds under test/bin races with itself across the two arms and
# depends on the machine's toolchain, which is a different question from parity.
# The two arms of one probe run one after the other; probes run in parallel.
# ---------------------------------------------------------------------------
FIX="$ROOT/test/stage_count_fixtures"

# Positive control for the tree arm: the on arm's `run hello` typechecks one
# module fewer (core is not elaborated).
runcount() {
  env "$1" MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" run "$HELLO" 2>&1 >/dev/null | awk -F'\t' '$2 == "typecheck.module" { print $3 }'
}
RON=$(runcount MEDAKA_ON=1)
ROFF=$(runcount MEDAKA_NO_INTERFACE=1)
for c in "$RON" "$ROFF"; do
  case "$c" in
    ''|*[!0-9]*) fail "tree arm not loaded: no run typecheck.module count (on='$RON' off='$ROFF'); a run that fails on the tree arm prints none" ;;
  esac
done
[ $((RON + 1)) -eq "$ROFF" ] || fail "tree arm not loaded: run hello typecheck.module on=$RON off=$ROFF, want off = on + 1"

# Engines corpora: run, then build and run the binary.
: > "$OUT/eall"
for c in test/engine_fixtures test/llvm_fixtures test/llvm_fixtures_typed test/wasm/fixtures test/wasm/fixtures_typed; do
  find "$ROOT/$c" -maxdepth 1 -name '*.mdk' -type f >> "$OUT/eall"
done
for sub in "$ROOT"/test/llvm_fixtures_modules/*/; do
  [ -f "${sub}main.mdk" ] && echo "${sub}main.mdk" >> "$OUT/eall"
done
LC_ALL=C sort "$OUT/eall" | sample "$EWANT" > "$OUT/elist"
EN=$(wc -l < "$OUT/elist")

cat > "$OUT/eone.sh" <<'EOS'
#!/bin/sh
arm="$1"; entry="$2"; pre="$3"
cd "$(dirname "$entry")" || exit 99
if [ "$arm" = a ]; then export MEDAKA_NO_INTERFACE=1; else export MEDAKA_STRICT=1; fi
timeout 60 "$M" run "$entry" > "$pre.out" 2> "$pre.err" < /dev/null
echo $? > "$pre.code"
MEDAKA_VM_LINK=require MEDAKA_VM_LINK_REPORT="$pre.vmreport" timeout 120 "$M" run --engine vm "$entry" > "$pre.vmout" 2> "$pre.vmerr" < /dev/null
echo $? > "$pre.vmcode"
timeout 120 "$M" build "$entry" -o "$pre.bin" > "$pre.bout" 2> "$pre.berr" < /dev/null
echo $? > "$pre.bcode"
if [ -x "$pre.bin" ]; then
  timeout 60 "$pre.bin" > "$pre.xout" 2> "$pre.xerr" < /dev/null
  echo $? > "$pre.xcode"
  rm -f "$pre.bin"
fi
sed -i "s#$pre\.bin#BIN#g" "$pre.bout" "$pre.berr"
EOS
n=0
: > "$OUT/ejobs"
while IFS= read -r e; do
  n=$((n + 1))
  printf '%s %s %s\n' a "$e" "$OUT/ea.$n" >> "$OUT/ejobs"
  printf '%s %s %s\n' b "$e" "$OUT/eb.$n" >> "$OUT/ejobs"
done < "$OUT/elist"
xargs -P "$JOBS" -L 1 sh "$OUT/eone.sh" < "$OUT/ejobs"

ebad=0; erun=0; vmlinked=0; i=0
: > "$OUT/EDIFFS"
while [ "$i" -lt "$n" ]; do
  i=$((i + 1))
  for arm in a b; do
    for code in code vmcode bcode xcode; do
      [ "$(cat "$OUT/e$arm.$i.$code" 2>/dev/null)" != 124 ] || fail "TIMEOUT arm $arm engines $code $(sed -n "${i}p" "$OUT/elist")"
    done
  done
  same=1
  for k in code out err vmcode vmout vmerr bcode bout berr xcode xout xerr; do
    if [ -f "$OUT/ea.$i.$k" ] || [ -f "$OUT/eb.$i.$k" ]; then
      cmp -s "$OUT/ea.$i.$k" "$OUT/eb.$i.$k" || same=0
    fi
  done
  [ "$(cat "$OUT/ea.$i.code" 2>/dev/null)" = 0 ] && erun=$((erun + 1))
  if grep -q '^path=linked ' "$OUT/eb.$i.vmreport" 2>/dev/null; then vmlinked=$((vmlinked + 1)); fi
  if [ "$same" = 0 ]; then
    ebad=$((ebad + 1))
    echo "$i $(sed -n "${i}p" "$OUT/elist")" >> "$OUT/EDIFFS"
  fi
done
echo "on/off run+VM+build: $EN engines entries, $erun run exit 0, $vmlinked VM linked, $ebad differ"
if [ "$ebad" -ne 0 ]; then
  head -20 "$OUT/EDIFFS"
  fail "parity differences between tree arm on and off (run / build)"
fi
[ "$erun" -gt 0 ] || fail "no engines entry ran; the corpora were not found"
[ "$vmlinked" -gt 0 ] || fail "no engines entry linked to the VM package"

# test (native and --engines vm), check-policy, manifest, repl.
find "$ROOT/test" -name '*_test.mdk' -type f | LC_ALL=C sort | while IFS= read -r f; do
  grep -q -E 'test/bin|build_oracles|build_wasm_oracle|MEDAKA_WASM_EMITTER' "$f" || echo "$f"
done | sample "$TWANT" > "$OUT/tlist"
echo "sampled tests: $(sed 's#.*/##' "$OUT/tlist" | tr '\n' ' ')"
: > "$OUT/probes"
for f in doc docimp props_doc arbitrary t_only test_probe; do
  echo "test_native_$f test $FIX/$f.mdk" >> "$OUT/probes"
  echo "test_vm_$f test --engines vm $FIX/$f.mdk" >> "$OUT/probes"
done
t=0
while IFS= read -r f; do
  t=$((t + 1))
  echo "test_native_s$t test $f" >> "$OUT/probes"
  echo "test_vm_s$t test --engines vm $f" >> "$OUT/probes"
done < "$OUT/tlist"
{
  echo "run_async run $FIX/async_main.mdk"
  echo "checkpolicy check-policy $FIX/hello.mdk"
  echo "manifest manifest $FIX/hello.mdk"
  echo "repl repl"
} >> "$OUT/probes"
printf '1 + 1\n' > "$OUT/repl.in"

cat > "$OUT/mone.sh" <<'EOS'
#!/bin/sh
name="$1"; shift
cd "$FIX" || exit 99
for arm in a b; do
  if [ "$arm" = a ]; then
    env MEDAKA_SEED=1 MEDAKA_NO_INTERFACE=1 timeout 300 "$M" "$@" > "$OUT/m.$arm.$name.out" 2> "$OUT/m.$arm.$name.err" < "$OUT/repl.in"
  else
    env MEDAKA_SEED=1 MEDAKA_STRICT=1 timeout 300 "$M" "$@" > "$OUT/m.$arm.$name.out" 2> "$OUT/m.$arm.$name.err" < "$OUT/repl.in"
  fi
  echo $? > "$OUT/m.$arm.$name.code"
done
EOS
export FIX OUT
mn=0
: > "$OUT/mjobs"
while IFS= read -r line; do
  mn=$((mn + 1))
  printf '%s\n' "$line" >> "$OUT/mjobs"
done < "$OUT/probes"
xargs -P "$JOBS" -L 1 sh "$OUT/mone.sh" < "$OUT/mjobs"
mbad=0
# A test that makes its own scratch directory prints its random name.
for f in "$OUT"/m.[ab].*.out "$OUT"/m.[ab].*.err; do
  sed -i -e 's#tmp\.[A-Za-z0-9]\{6,\}#tmp.X#g' -e 's#medaka_build_[A-Za-z0-9]\{6,\}#medaka_build_X#g' "$f"
done
while IFS= read -r line; do
  name=${line%% *}
  for arm in a b; do
    [ "$(cat "$OUT/m.$arm.$name.code" 2>/dev/null)" != 124 ] || fail "TIMEOUT arm $arm $name"
  done
  for k in out err code; do
    cmp -s "$OUT/m.a.$name.$k" "$OUT/m.b.$name.$k" || { mbad=$((mbad + 1)); echo "DIFF $name $k"; }
  done
done < "$OUT/probes"
echo "on/off test/check-policy/manifest/repl: $mn probes, $mbad differing streams"
[ "$mbad" -eq 0 ] || fail "parity differences between tree arm on and off (test / misc verbs)"

# Fallback rows. Each runs in a scratch MEDAKA_ROOT whose stdlib/core.mdke is
# altered (the tree's own file is never touched). A stale file must give the
# disabled arm's output plus exactly one notice; missing and disabled are silent.
FB="$OUT/fb"
mkdir -p "$FB"
DOC="$FIX/doc.mdk"

mkroot() {
  r="$FB/root.$1"
  mkdir -p "$r"
  cp -r "$ROOT/stdlib" "$r/stdlib"
  cp -r "$ROOT/compiler" "$r/compiler"
  ln -s "$ROOT/runtime" "$r/runtime"
}

# fbrow NAME ENVASSIGN: every verb under the scratch root; results in $FB/NAME/.
fbrow() {
  name=$1; envx=$2; r="$FB/root.$name"; o="$FB/$name"
  mkdir -p "$o"
  e() { env MEDAKA_ROOT="$r" MEDAKA_SEED=1 "$envx" "$@"; }
  e "$M" run "$HELLO" > "$o/run.out" 2> "$o/run.err" < /dev/null; echo $? > "$o/run.code"
  e MEDAKA_STAGE_COUNTS=1 "$M" run "$HELLO" 2>&1 > /dev/null < /dev/null | awk -F'\t' '$2 == "typecheck.module" { print $3 }' > "$o/run.stage"
  e "$M" run --json "$HELLO" > "$o/runj.out" 2> "$o/runj.err" < /dev/null; echo $? > "$o/runj.code"
  e MEDAKA_STRICT=1 "$M" run "$HELLO" > "$o/runs.out" 2> "$o/runs.err" < /dev/null; echo $? > "$o/runs.code"
  e "$M" build "$HELLO" -o "$o/bin" > "$o/build.out" 2> "$o/build.err" < /dev/null; echo $? > "$o/build.code"
  sed -i "s#$o/bin#BIN#g" "$o/build.out" "$o/build.err"
  "$o/bin" > "$o/bin.out" 2>&1 < /dev/null; echo $? > "$o/bin.code"; rm -f "${o:?}/bin"
  e "$M" build --json "$HELLO" -o "$o/binj" > "$o/buildj.out" 2> "$o/buildj.err" < /dev/null; echo $? > "$o/buildj.code"; rm -f "${o:?}/binj"
  sed -i "s#$o/binj#BIN#g" "$o/buildj.out" "$o/buildj.err"
  e MEDAKA_STRICT=1 "$M" build "$HELLO" -o "$o/bins" > "$o/builds.out" 2> "$o/builds.err" < /dev/null; echo $? > "$o/builds.code"; rm -f "${o:?}/bins"
  e "$M" test "$DOC" > "$o/test.out" 2> "$o/test.err" < /dev/null; echo $? > "$o/test.code"
  e MEDAKA_STRICT=1 "$M" test "$DOC" > "$o/tests.out" 2> "$o/tests.err" < /dev/null; echo $? > "$o/tests.code"
}

want() { [ "$1" = "$2" ] || fail "fallback row $ROWNAME: $3 (want '$2', got '$1')"; }

mkroot disabled
fbrow disabled MEDAKA_NO_INTERFACE=1
D="$FB/disabled"
[ "$(cat "$D/run.code")" = 0 ] || fail "fallback reference: run hello exits $(cat "$D/run.code")"
[ -s "$D/run.out" ] || fail "fallback reference: run hello printed nothing"
ROFFS=$(cat "$D/run.stage")

fbcheck() {
  ROWNAME=$1; comp=$2
  o="$FB/$1"
  line="prelude trees stale: elaborating stdlib/core.mdk ($comp)"
  for k in run.out run.code bin.out bin.code test.out test.code; do
    cmp -s "$o/$k" "$D/$k" || fail "fallback row $ROWNAME: $k differs from the disabled arm"
  done
  want "$(cat "$o/run.stage")" "$ROFFS" "run hello typecheck.module is not the disabled arm's (the fallback elaborates core)"
  if [ -n "$comp" ]; then
    printf '%s\n' "$line" > "$o/line"
    cmp -s "$o/run.err" "$o/line" || fail "fallback row $ROWNAME: run stderr is not exactly the one stale line"
    cmp -s "$o/build.err" "$o/line" || fail "fallback row $ROWNAME: build stderr is not exactly the one stale line"
    cmp -s "$o/test.err" "$o/line" || fail "fallback row $ROWNAME: test stderr is not exactly the one stale line (the native child must stay silent)"
    grep -F -q "\"stalePreludeTrees\":\"$line\"" "$o/runj.err" || fail "fallback row $ROWNAME: run --json stderr lacks stalePreludeTrees"
    cat "$o/buildj.out" "$o/buildj.err" | grep -F -q "\"stalePreludeTrees\":\"$line\"" || fail "fallback row $ROWNAME: build --json lacks stalePreludeTrees"
    for v in runs builds tests; do
      want "$(cat "$o/$v.code")" 1 "STRICT $v exit code"
      grep -F -q "$line" "$o/$v.err" || fail "fallback row $ROWNAME: STRICT $v stderr lacks the stale line"
    done
  else
    for k in run.err build.err test.err runj.err; do
      [ ! -s "$o/$k" ] || fail "fallback row $ROWNAME: $k is not empty: $(head -c 200 "$o/$k")"
    done
    if cat "$o/buildj.out" "$o/buildj.err" | grep -q stalePreludeTrees; then
      fail "fallback row $ROWNAME: build --json carries a stale notice"
    fi
    for v in runs builds tests; do
      want "$(cat "$o/$v.code")" 0 "STRICT $v exit code"
    done
  fi
}

mkroot header
sed -i '1s/(compiler \([0-9a-f]*\))/(compiler 0\1)/' "$FB/root.header/stdlib/core.mdke"
fbrow header MEDAKA_ON=1
fbcheck header compiler

mkroot truncated
head -c 100000 "$ROOT/stdlib/core.mdke" > "$FB/root.truncated/stdlib/core.mdke"
fbrow truncated MEDAKA_ON=1
fbcheck truncated file

mkroot version
sed -i '1s/^(medaka-elab [0-9]* /(medaka-elab 9 /' "$FB/root.version/stdlib/core.mdke"
fbrow version MEDAKA_ON=1
fbcheck version format

mkroot missing
rm -f "$FB/root.missing/stdlib/core.mdke"
fbrow missing MEDAKA_ON=1
fbcheck missing ""

# The tree arm needs the interface too: a core.mdki that does not load beside a
# fresh core.mdke is a stale verdict, not a silent fallback.
mkroot ifacecompiler
sed -i '1s/(compiler \([0-9a-f]*\))/(compiler 0\1)/' "$FB/root.ifacecompiler/stdlib/core.mdki"
fbrow ifacecompiler MEDAKA_ON=1
fbcheck ifacecompiler "interface compiler"

mkroot ifacenewline
isz=$(wc -c < "$ROOT/stdlib/core.mdki")
head -c $((isz - 1)) "$ROOT/stdlib/core.mdki" > "$FB/root.ifacenewline/stdlib/core.mdki"
fbrow ifacenewline MEDAKA_ON=1
fbcheck ifacenewline "interface file"

mkroot ifacemissing
rm -f "$FB/root.ifacemissing/stdlib/core.mdki"
fbrow ifacemissing MEDAKA_ON=1
fbcheck ifacemissing "interface"

# The declarations file (stdlib/core.mdkd): a stale or unreadable one makes the
# loader parse stdlib/core.mdk itself, prints exactly one decls line, and leaves
# every verb's stdout as the fresh arm's. The trees (.mdke) and the interface
# (.mdki) stay fresh, so the only notice is the decls line.

# redigest FILE: rewrite the header's digest to cover the body as it now stands.
redigest() {
  f=$1
  tail -n +2 "$f" > "$f.body"
  if command -v sha256sum >/dev/null 2>&1; then
    d=$(sha256sum < "$f.body" | cut -d' ' -f1)
  else
    d=$(shasum -a 256 < "$f.body" | cut -d' ' -f1)
  fi
  head -n 1 "$f" | sed "s/(digest [0-9a-f]*)/(digest $d)/" > "$f.new"
  cat "$f.body" >> "$f.new"
  mv "$f.new" "$f"
  rm -f "$f.body"
}

fbdrow() {
  name=$1; r="$FB/root.$name"; o="$FB/$name"
  mkdir -p "$o"
  e() { env MEDAKA_ROOT="$r" MEDAKA_ON=1 "$@"; }
  e "$M" run "$HELLO" > "$o/run.out" 2> "$o/run.err" < /dev/null; echo $? > "$o/run.code"
  e MEDAKA_STRICT=1 "$M" run "$HELLO" > "$o/runs.out" 2> "$o/runs.err" < /dev/null; echo $? > "$o/runs.code"
  e "$M" check "$HELLO" > "$o/check.out" 2> "$o/check.err" < /dev/null; echo $? > "$o/check.code"
  e MEDAKA_STRICT=1 "$M" check "$HELLO" > "$o/checks.out" 2> "$o/checks.err" < /dev/null; echo $? > "$o/checks.code"
}

fbdcheck() {
  ROWNAME=$1; comp=$2
  o="$FB/$1"
  line="prelude decls stale: parsing stdlib/core.mdk ($comp)"
  printf '%s\n' "$line" > "$o/line"
  for k in run.out run.code check.out check.code; do
    cmp -s "$o/$k" "$FD/$k" || fail "fallback row $ROWNAME: $k differs from the fresh arm"
  done
  cmp -s "$o/run.err" "$o/line" || fail "fallback row $ROWNAME: run stderr is not exactly the one decls line"
  cmp -s "$o/check.err" "$o/line" || fail "fallback row $ROWNAME: check stderr is not exactly the one decls line"
  for v in runs checks; do
    want "$(cat "$o/$v.code")" 1 "STRICT $v exit code"
    grep -F -q "$line" "$o/$v.err" || fail "fallback row $ROWNAME: STRICT $v stderr lacks the decls line"
  done
  want "$(cat "$o/run.code")" 0 "run exit code"
}

mkroot decls_fresh
fbdrow decls_fresh
FD="$FB/decls_fresh"
for k in run.err check.err; do
  [ ! -s "$FD/$k" ] || fail "fallback row decls_fresh: $k is not empty: $(head -c 200 "$FD/$k")"
done
cmp -s "$FD/run.out" "$D/run.out" || fail "fallback row decls_fresh: run stdout differs from the disabled arm"

mkroot dheader
sed -i '1s/(compiler \([0-9a-f]*\))/(compiler 0\1)/' "$FB/root.dheader/stdlib/core.mdkd"
fbdrow dheader
fbdcheck dheader compiler
# A header edit of the declarations file alone leaves the interface fresh.
cmp -s "$FB/root.dheader/stdlib/core.mdki" "$ROOT/stdlib/core.mdki" || fail "fallback row dheader: the interface changed"

mkroot dtruncated
head -c 100000 "$ROOT/stdlib/core.mdkd" > "$FB/root.dtruncated/stdlib/core.mdkd"
fbdrow dtruncated
fbdcheck dtruncated file

mkroot dversion
sed -i '1s/^(medaka-decls [0-9]* /(medaka-decls 99 /' "$FB/root.dversion/stdlib/core.mdkd"
fbdrow dversion
fbdcheck dversion format

mkroot dmissing
rm -f "$FB/root.dmissing/stdlib/core.mdkd"
fbdrow dmissing
fbdcheck dmissing missing

# A body whose digest is right but which is not two declaration lists.
mkroot dundecodable
head -n 2 "$ROOT/stdlib/core.mdkd" > "$FB/root.dundecodable/stdlib/core.mdkd"
printf '(not a declaration list)\n(neither is this)\n' >> "$FB/root.dundecodable/stdlib/core.mdkd"
redigest "$FB/root.dundecodable/stdlib/core.mdkd"
fbdrow dundecodable
fbdcheck dundecodable file

# A program that does not parse still reports the declarations file once: `run`
# stops on the parse error, and the one decls line comes with it, not a second
# one and not none. A fresh root prints no line.
PERR="$FB/perr.mdk"
printf 'main = (\n' > "$PERR"
perrrow() {
  ROWNAME=perr_$1
  env MEDAKA_ROOT="$FB/root.$1" MEDAKA_ON=1 "$M" run "$PERR" > "$FB/$1/perr.out" 2> "$FB/$1/perr.err" < /dev/null; echo $? > "$FB/$1/perr.code"
  want "$(cat "$FB/$1/perr.code")" 1 "run of an unparsable program exit code"
  want "$(grep -c '^prelude decls stale' "$FB/$1/perr.err")" "$2" "decls lines on stderr"
}
perrrow dmissing 1
perrrow decls_fresh 0

for r in dheader dtruncated dversion dundecodable; do
  if cmp -s "$FB/root.$r/stdlib/core.mdkd" "$ROOT/stdlib/core.mdkd"; then fail "fallback row $r: the edit did not change the file"; fi
done
if [ -e "$FB/root.dmissing/stdlib/core.mdkd" ]; then fail "fallback row dmissing: the file is still there"; fi

fbcheck disabled ""
if cmp -s "$FB/root.header/stdlib/core.mdke" "$ROOT/stdlib/core.mdke"; then fail "fallback row header: the edit did not change the file"; fi
if cmp -s "$FB/root.version/stdlib/core.mdke" "$ROOT/stdlib/core.mdke"; then fail "fallback row version: the edit did not change the file"; fi
if cmp -s "$FB/root.ifacecompiler/stdlib/core.mdki" "$ROOT/stdlib/core.mdki"; then fail "fallback row ifacecompiler: the edit did not change the file"; fi
if cmp -s "$FB/root.ifacenewline/stdlib/core.mdki" "$ROOT/stdlib/core.mdki"; then fail "fallback row ifacenewline: the edit did not change the file"; fi
# The module files (stdlib/<m>.mdki). The program imports list and path (path
# imports list and string): on the on arm with every file fresh it typechecks
# itself alone (1); with core and the modules checked it typechecks core, list,
# char, string, seq, path and itself (7). A stale module file must give the disabled arm's
# stdout and exit code plus the stale notice, and the modules it names are
# checked; a missing file and the disabled arm are silent. The scratch root holds
# no compiler/ directory, so a source edit does not add the stale-binary
# warning to stderr.
MP="$FB/modprog.mdk"
printf 'import list.{reverse}\nimport path.{basename}\n\nmain = println (debug (reverse [1, 2]) ++ basename "a/b")\n' > "$MP"
CORE_LINE="prelude interface stale: checking stdlib/core.mdk (sources)"

mkmroot() {
  mkroot "m$1"
  rm -rf "$FB/root.m$1/compiler"
}

# mrow NAME ENVX [CHECK-ARGS]: both arms in the scratch root for NAME, with the
# notice lines the row expects (one per line) in $FB/m.NAME/want.
mrow() {
  name=$1; envx=$2; shift 2
  r="$FB/root.m$name"; o="$FB/m.$name"
  mkdir -p "$o"
  for arm in a b; do
    if [ "$arm" = a ]; then x=MEDAKA_NO_INTERFACE=1; else x=$envx; fi
    env MEDAKA_ROOT="$r" "$x" timeout 120 "$M" check "$@" "$MP" > "$o/$arm.out" 2> "$o/$arm.err" < /dev/null; echo $? > "$o/$arm.code"
    env MEDAKA_ROOT="$r" "$x" timeout 120 "$M" check --json "$@" "$MP" > "$o/$arm.jout" 2> "$o/$arm.jerr" < /dev/null; echo $? > "$o/$arm.jcode"
    env MEDAKA_ROOT="$r" "$x" MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" check "$@" "$MP" 2>&1 > /dev/null < /dev/null | awk -F'\t' '$2 == "typecheck.module" { print $3 }' > "$o/$arm.cnt"
  done
  env MEDAKA_ROOT="$r" "$envx" MEDAKA_STRICT=1 timeout 120 "$M" check "$@" "$MP" > "$o/strict.out" 2> "$o/strict.err" < /dev/null; echo $? > "$o/strict.code"
}

# mcheck NAME COUNT-ON: the on arm's stdout and exit code are the off arm's for
# `check` and `check --json`, both arms typecheck the counts stated, the off arm
# is silent, and the on arm's stderr is exactly the lines in want (none when want
# is empty). The strict run exits 1 with the first line (a stale file stops the
# verb at the first verdict), or 0 and silent.
mcheck() {
  ROWNAME=$1; o="$FB/m.$1"
  for k in out code jout jcode; do
    cmp -s "$o/a.$k" "$o/b.$k" || fail "module row $ROWNAME: $k differs from the disabled arm"
  done
  want "$(cat "$o/a.code")" 0 "disabled arm exit code (the probe program must check clean)"
  want "$(cat "$o/a.cnt")" "${OFFN:-7}" "disabled arm typecheck.module (the prelude, the program's modules and the program)"
  want "$(cat "$o/b.cnt")" "$2" "enabled arm typecheck.module"
  for k in a.err a.jerr; do
    [ ! -s "$o/$k" ] || fail "module row $ROWNAME: $k is not empty: $(head -c 200 "$o/$k")"
  done
  cmp -s "$o/b.err" "$o/want" || fail "module row $ROWNAME: check stderr is not exactly the expected notice: $(head -c 400 "$o/b.err")"
  cmp -s "$o/b.jerr" "$o/want" || fail "module row $ROWNAME: check --json stderr is not exactly the expected notice: $(head -c 400 "$o/b.jerr")"
  if [ -s "$o/want" ]; then
    want "$(cat "$o/strict.code")" 1 "STRICT exit code"
    l=$(head -n 1 "$o/want")
    grep -F -q "$l" "$o/strict.err" || fail "module row $ROWNAME: STRICT stderr lacks '$l': $(head -c 400 "$o/strict.err")"
  else
    want "$(cat "$o/strict.code")" 0 "STRICT exit code"
    [ ! -s "$o/strict.err" ] || fail "module row $ROWNAME: STRICT stderr is not empty"
  fi
  printf 'module row %s: out/code equal, typecheck.module on=%s off=%s, %s notice line(s)\n' "$ROWNAME" "$2" "$(cat "$o/a.cnt")" "$(wc -l < "$o/want" | tr -d ' ')"
}

# mwant NAME LINE...: the notice lines row NAME expects.
mwant() {
  mkdir -p "$FB/m.$1"
  : > "$FB/m.$1/want"
  n=$1; shift
  for l in "$@"; do printf '%s\n' "$l" >> "$FB/m.$n/want"; done
}

# mdiffers NAME FILE: the row's edit changed FILE.
mdiffers() {
  if cmp -s "$FB/root.m$1/stdlib/$2" "$ROOT/stdlib/$2"; then fail "module row $1: the edit did not change stdlib/$2"; fi
}


# fresh: every file served.
mkmroot fresh
mrow fresh MEDAKA_ON=1
mwant fresh
mcheck fresh 1

# (a) a byte altered inside the chosen section (the first section, the full IO
# join): the section's digest refuses it, so list is checked and its dependent
# path is checked with it; the notice names list's file.
mkmroot chosen
sed -i '3s/e/E/' "$FB/root.mchosen/stdlib/list.mdki"
mdiffers chosen list.mdki
mrow chosen MEDAKA_ON=1
mwant chosen "stdlib module interfaces stale: checking stdlib/list.mdk (file)"
mcheck chosen 3

# (b) the file truncated in half.
mkmroot truncated
head -c $(( $(wc -c < "$ROOT/stdlib/list.mdki") / 2 )) "$ROOT/stdlib/list.mdki" > "$FB/root.mtruncated/stdlib/list.mdki"
mdiffers truncated list.mdki
mrow truncated MEDAKA_ON=1
mwant truncated "stdlib module interfaces stale: checking stdlib/list.mdk (file)"
mcheck truncated 3

# (c) a foreign version in the header.
mkmroot version
sed -i '1s/^(medaka-module [0-9]* /(medaka-module 8 /' "$FB/root.mversion/stdlib/list.mdki"
mdiffers version list.mdki
mrow version MEDAKA_ON=1
mwant version "stdlib module interfaces stale: checking stdlib/list.mdk (format)"
mcheck version 3

# (d) the file removed: silent, and the importer is checked with it.
mkmroot removed
rm -f "$FB/root.mremoved/stdlib/list.mdki"
mrow removed MEDAKA_ON=1
mwant removed
mcheck removed 3

# (e) MEDAKA_NO_INTERFACE=1 on the on arm too: every module and core are checked.
mkmroot disabled
mrow disabled MEDAKA_NO_INTERFACE=1
mwant disabled
mcheck disabled 7

# (f) a stale import beside a fresh dependent: list's source is edited and its
# file and path's are kept, so both are checked; string stays served.
mkmroot import
printf -- '-- edited\n' >> "$FB/root.mimport/stdlib/list.mdk"
mdiffers import list.mdk
mrow import MEDAKA_ON=1
mwant import "stdlib module interfaces stale: checking stdlib/list.mdk (source), stdlib/path.mdk (imports)"
mcheck import 3

# (g) the prelude's text edited with every side file kept: core's own interface
# is stale (checked, with its notice), and every module file is refused for the
# prelude; string and path follow their imports.
mkmroot prelude
printf -- '-- edited\n' >> "$FB/root.mprelude/stdlib/core.mdk"
mdiffers prelude core.mdk
mrow prelude MEDAKA_ON=1
mwant prelude "$CORE_LINE" "stdlib module interfaces stale: checking stdlib/list.mdk (prelude), stdlib/char.mdk (prelude), stdlib/seq.mdk (prelude), stdlib/string.mdk (imports), stdlib/path.mdk (imports)"
mcheck prelude 7

# (h) --target wasmgc/edge: the files hold no section for that join, so core and
# every module are checked, silently.
mkmroot edge
mrow edge MEDAKA_ON=1 --target wasmgc/edge
mwant edge
mcheck edge 7

echo "fallback rows: header, truncated, version, missing, interface compiler/newline/missing, decls header/truncated/version/missing/undecodable, parse error, disabled ok"
# (i) another module's file under u8's name: its header names list, so u8's file
# is stale in `module`, u8 is checked and core stays served.  The program imports
# u8 alone, so the disabled arm checks core, u8 and the program.
mkmroot module
cp "$ROOT/stdlib/list.mdki" "$FB/root.mmodule/stdlib/u8.mdki"
mdiffers module u8.mdki
printf 'import u8.{toInt, truncate}\n\nmain = println (debug (toInt (truncate 300)))\n' > "$FB/u8prog.mdk"
MP="$FB/u8prog.mdk"; OFFN=3
mrow module MEDAKA_ON=1
mwant module "stdlib module interfaces stale: checking stdlib/u8.mdk (module)"
mcheck module 2
MP="$FB/modprog.mdk"; unset OFFN

# (j) a module file written by another compiler: list's header names a compiler
# identity other than this binary's, so it is stale in `compiler`; path follows its
# import.
mkmroot compiler
sed -i '1s/(compiler [0-9a-f]*)/(compiler 0000)/' "$FB/root.mcompiler/stdlib/list.mdki"
mdiffers compiler list.mdki
mrow compiler MEDAKA_ON=1
mwant compiler "stdlib module interfaces stale: checking stdlib/list.mdk (compiler)"
mcheck compiler 3

# Raw-tree diagnostics ride in the module's file. `wrow` runs the scratch root
# NAME's program $WP on both arms for `check` and `check --json`, and the row
# compares them whole (stdout, stderr, exit code): a served module is not judged
# again, so what its body said must still be said.
wrow() {
  name=$1
  r="$FB/root.m$name"; o="$FB/w.$name"
  mkdir -p "$o"
  for arm in a b; do
    if [ "$arm" = a ]; then x=MEDAKA_NO_INTERFACE=1; else x=MEDAKA_ON=1; fi
    env MEDAKA_ROOT="$r" "$x" timeout 120 "$M" check "$WP" > "$o/$arm.out" 2> "$o/$arm.err" < /dev/null; echo $? > "$o/$arm.code"
    env MEDAKA_ROOT="$r" "$x" timeout 120 "$M" check --json "$WP" > "$o/$arm.jout" 2> "$o/$arm.jerr" < /dev/null; echo $? > "$o/$arm.jcode"
    env MEDAKA_ROOT="$r" "$x" MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" check "$WP" 2>&1 > /dev/null < /dev/null | awk -F'\t' '$2 == "typecheck.module" { print $3 }' > "$o/$arm.cnt"
  done
  for k in out err code jout jerr jcode; do
    cmp -s "$o/a.$k" "$o/b.$k" || fail "carried row $name: $k differs from the disabled arm"
  done
}

# (k) a stdlib module whose body gives a guard warning and a non-exhaustive
# clause warning, and declares an interface method spelled like a prelude
# function: `interface write` records them in the file, the on arm serves the
# module (one module typechecked, against the disabled arm's three) and still
# says all three, the guard and clause warnings as the count line on `check` and
# as rows on `check --json`, the shadow with its location on both.
mkmroot warn
cat > "$FB/root.mwarn/stdlib/zzwarn.mdk" <<'EOS'
-- A probe module.

export interface Neqable a where
  neq : a -> a -> Bool

export
classify : Int -> String
classify n
  | n > 0 = "pos"
  | n < 0 = "neg"

export
firstOr : List Int -> Int
firstOr (x :: _) = x
EOS
env MEDAKA_ROOT="$FB/root.mwarn" timeout 300 "$M" interface write "$FB/root.mwarn/stdlib/zzwarn.mdk" > "$FB/warn.write" 2>&1 || fail "carried row warn: interface write failed: $(head -c 400 "$FB/warn.write")"
[ -f "$FB/root.mwarn/stdlib/zzwarn.mdki" ] || fail "carried row warn: interface write left no zzwarn.mdki"
printf 'import zzwarn.{classify}\n\nmain = println (classify 3)\n' > "$FB/zzwarnprog.mdk"
WP="$FB/zzwarnprog.mdk"
wrow warn
ROWNAME=warn
want "$(cat "$FB/w.warn/a.code")" 0 "disabled arm exit code (warnings do not fail a check)"
want "$(cat "$FB/w.warn/a.cnt")" 3 "disabled arm typecheck.module (the prelude, zzwarn and the program)"
want "$(cat "$FB/w.warn/b.cnt")" 1 "enabled arm typecheck.module (zzwarn is served)"
grep -F -q "2 further diagnostics in imported modules" "$FB/w.warn/b.err" || fail "carried row warn: check lacks the further-diagnostics line: $(head -c 400 "$FB/w.warn/b.err")"
for c in W-GUARD-INEXHAUSTIVE W-NONEXHAUSTIVE-CLAUSES W-PRELUDE-METHOD-SHADOW; do
  for arm in a b; do
    grep -F -q "$c" "$FB/w.warn/$arm.jout" || fail "carried row warn: arm $arm check --json lacks $c"
  done
done
for arm in a b; do
  grep -F -q "zzwarn.mdk:4:2: interface method \`neq\` shadows the prelude function" "$FB/w.warn/$arm.err" || fail "carried row warn: arm $arm check lacks the prelude-method-shadow warning with its location: $(head -c 400 "$FB/w.warn/$arm.err")"
done
echo "carried row warn: check and check --json equal the disabled arm, typecheck.module on=1 off=3, the three warnings said"

# (l) a stdlib module with an unbound name in a body is never written, so it is
# never served: `interface write` fails and leaves no file, and `check` of an
# importer reports the error through the full path on both arms.
mkmroot err
cat > "$FB/root.merr/stdlib/zzerr.mdk" <<'EOS'
-- A probe module.

export
broken : Int -> Int
broken n = n + missingName
EOS
if env MEDAKA_ROOT="$FB/root.merr" timeout 300 "$M" interface write "$FB/root.merr/stdlib/zzerr.mdk" > "$FB/err.write" 2>&1; then
  fail "carried row err: interface write accepted a module with an unbound name"
fi
[ ! -e "$FB/root.merr/stdlib/zzerr.mdki" ] || fail "carried row err: interface write left zzerr.mdki"
printf 'import zzerr.{broken}\n\nmain = println (broken 3)\n' > "$FB/zzerrprog.mdk"
WP="$FB/zzerrprog.mdk"
wrow err
ROWNAME=err
want "$(cat "$FB/w.err/a.code")" 1 "disabled arm exit code"
grep -F -q "R-UNBOUND" "$FB/w.err/b.jout" || fail "carried row err: check --json lacks R-UNBOUND: $(head -c 400 "$FB/w.err/b.jout")"
echo "carried row err: no file written, check and check --json equal the disabled arm, exit 1 with R-UNBOUND"

# (m) a stdlib test sibling whose subject another loaded stdlib module imports:
# the drive checks the subject, so zzdep misses its key and is checked with it,
# and neither is served nor handed on as declaration heads. Both modules have
# fresh files. `check` and `check --json` of the sibling by absolute path equal
# the disabled arm and exit 0.
mkmroot sib
cat > "$FB/root.msib/stdlib/zzsub.mdk" <<'EOS'
-- A probe subject.

export
base : Int -> Int
base n = n + 1
EOS
cat > "$FB/root.msib/stdlib/zzdep.mdk" <<'EOS'
-- A probe module importing the subject.
import zzsub.{base}

export
twice : Int -> Int
twice n = base (base n)
EOS
cat > "$FB/root.msib/stdlib/zzsub_test.mdk" <<'EOS'
import zzdep.{twice}
import zzsub.{base}

main = println (twice (base 1))
EOS
env MEDAKA_ROOT="$FB/root.msib" timeout 300 "$M" interface write "$FB/root.msib/stdlib/zzsub.mdk" "$FB/root.msib/stdlib/zzdep.mdk" > "$FB/sib.write" 2>&1 || fail "sibling row: interface write failed: $(head -c 400 "$FB/sib.write")"
[ -f "$FB/root.msib/stdlib/zzsub.mdki" ] && [ -f "$FB/root.msib/stdlib/zzdep.mdki" ] || fail "sibling row: interface write left no zzsub.mdki and zzdep.mdki"
WP="$FB/root.msib/stdlib/zzsub_test.mdk"
wrow sib
ROWNAME=sib
want "$(cat "$FB/w.sib/a.code")" 0 "sibling row: disabled arm exit code"
want "$(cat "$FB/w.sib/b.code")" 0 "sibling row: enabled arm exit code"
want "$(cat "$FB/w.sib/b.jcode")" 0 "sibling row: enabled arm check --json exit code"
echo "sibling row: check and check --json of a stdlib test sibling whose subject a loaded module imports equal the disabled arm, exit 0"

# Exercise the run drive with the same roots used by the check rows. The
# stale file's single notice is the only permitted difference from the
# disabled arm. Closed and JSON runs keep the full drive.
vmrow() {
  vmname=$1
  vmsetting=$2
  vmarg=$3
  vmroot="$FB/root.m$vmname"
  vmout="$FB/vm.$vmname.$vmsetting.$vmarg"
  mkdir -p "$vmout"
  for arm in a b; do
    if [ "$arm" = a ]; then vmenv=MEDAKA_NO_INTERFACE=1; else vmenv=$vmsetting; fi
    if [ "$vmarg" = json ]; then
      env MEDAKA_ROOT="$vmroot" "$vmenv" timeout 120 "$M" run --engine vm --json "$MP" > "$vmout/$arm.out" 2> "$vmout/$arm.err" < /dev/null
    else
      env MEDAKA_ROOT="$vmroot" "$vmenv" timeout 120 "$M" run --engine vm "$MP" > "$vmout/$arm.out" 2> "$vmout/$arm.err" < /dev/null
    fi
    code=$?
    [ "$code" -ne 124 ] || fail "TIMEOUT arm $arm VM fallback $vmname $vmarg"
    printf '%s\n' "$code" > "$vmout/$arm.code"
  done
  for k in out code; do
    cmp -s "$vmout/a.$k" "$vmout/b.$k" || fail "VM fallback $vmname $vmarg: $k differs from disabled arm"
  done
  want "$(cat "$vmout/a.code")" 0 "VM fallback $vmname $vmarg exit code"
  [ ! -s "$vmout/a.err" ] || fail "VM fallback $vmname $vmarg: disabled arm wrote stderr"
  if [ "$vmname" = chosen ] && [ "$vmarg" != json ]; then
    printf '%s\n' 'stdlib module interfaces stale: checking stdlib/list.mdk (file)' > "$vmout/want"
  else
    : > "$vmout/want"
  fi
  cmp -s "$vmout/b.err" "$vmout/want" || fail "VM fallback $vmname $vmarg: unexpected stderr: $(head -c 400 "$vmout/b.err")"
}
vmrow fresh MEDAKA_ON=1 normal
vmrow chosen MEDAKA_ON=1 normal
vmrow removed MEDAKA_ON=1 normal
vmrow disabled MEDAKA_NO_INTERFACE=1 normal
vmrow fresh MEDAKA_VM_LINK=closed normal
vmrow fresh MEDAKA_ON=1 json

# A closed path must not accidentally run the served drive.
VMCLOSED=$(env MEDAKA_VM_LINK=closed MEDAKA_STAGE_COUNTS=1 timeout 120 "$M" run --engine vm "$STARTUP4" 2>&1 >/dev/null | awk -F'\t' '$2 == "typecheck.module" { print $3 }')
[ "$VMCLOSED" = 17 ] || fail "VM closed fallback: startup4 typecheck.module='$VMCLOSED', want 17"

echo "module file rows: fresh, chosen section, truncated, version, removed, disabled, stale import, prelude text, target edge, module, compiler ok"
# The plain build reports its own parse fallback. A native test's supervisor
# reports it once even though the probe forces emitter provenance to be strict.
syntax_root="$FB/root.mfresh"
syntax_file="$syntax_root/stdlib/list.mdkd"
head -c $(( $(wc -c < "$ROOT/stdlib/list.mdkd") / 2 )) "$ROOT/stdlib/list.mdkd" > "$syntax_file"
printf '%s\n' 'stdlib/list.mdkd stale (file): parsing source' > "$FB/syntax.notice"
syntax_fallback() {
  verb=$1
  env MEDAKA_ROOT="$syntax_root" MEDAKA_NO_INTERFACE=1 MEDAKA_SEED=1 timeout 120 "$M" "$@" > "$FB/syntax.off" 2> "$FB/syntax.err" || fail "$verb: source control failed"
  [ ! -s "$FB/syntax.err" ] || fail "$verb: source control wrote stderr"
  env MEDAKA_ROOT="$syntax_root" MEDAKA_SEED=1 timeout 120 "$M" "$@" > "$FB/syntax.on" 2> "$FB/syntax.err" || fail "$verb: syntax fallback failed"
  cmp -s "$FB/syntax.off" "$FB/syntax.on" || fail "$verb: syntax fallback changed stdout"
  cmp -s "$FB/syntax.notice" "$FB/syntax.err" || fail "$verb: expected one syntax notice"
  env MEDAKA_ROOT="$syntax_root" MEDAKA_STRICT=1 MEDAKA_SEED=1 timeout 120 "$M" "$@" > "$FB/syntax.strict" 2> "$FB/syntax.err"
  want "$?" 1 "$verb strict syntax exit"
  [ ! -s "$FB/syntax.strict" ] || fail "$verb: strict syntax refusal wrote stdout"
  cmp -s "$FB/syntax.notice" "$FB/syntax.err" || fail "$verb: wrong strict syntax refusal"
}
syntax_fallback build "$FB/modprog.mdk" -o "$FB/syntax.bin"
syntax_fallback test "$FIX/docimp.mdk"
echo "module syntax fallback: build and native test agree with source and refuse under strict mode"
echo PASS
