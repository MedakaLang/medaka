#!/bin/sh
# Native-only regression assertions for two compiler lexer/parser fixes.
# Requires ./medaka built (FORCE_EMITTER_REBUILD=1 make medaka).
#   #2  `/=` → located, helpful error (not a mislocated "Parse error").
#   #3  multiline `let` RHS (bare-INDENT block) followed by `if/then/else`
#       must `check` cleanly (oracle accepts it; the bug was compiler-parser).
# These are NATIVE-ONLY: the frozen OCaml oracle mislocates #2 and accepts #3
# (so they are deliberately NOT in test/diff_fixtures/).
#
# ── THIS GATE RAN NOWHERE UNTIL 2026-07-13 (T8) ──────────────────────────────
#
# It is a real gate — 11 assertions, `exit $fail` — but nothing invoked it. Not
# run_gates.sh (which globs only `test/diff_compiler_*.sh`), not the Makefile, not
# ci.yml. And it lives one directory DOWN from test/, so even the coverage gate that
# polices "every gate must run in CI" could not see it: that gate enumerated
# `test/*.sh` + `test/wasm/*.sh`, and this is `test/native_fixtures/run.sh`.
#
# When it was finally run, it was RED — 9 ok, 2 failing — and had been for an unknown
# length of time. One failure was a REAL COMPILER BUG (see the EXPECTED-FAILURE ledger
# below); the other was a stale assertion in this file, pinning an em-dash the
# diagnostic no longer uses (the message itself is correct, and better). That is what
# a gate nobody runs decays into: you cannot tell the regression from the rot.
#
# ── EXPECTED-FAILURE LEDGER ──────────────────────────────────────────────────
#
# A LEDGER, NOT A SKIP-LIST (see test/CHECK-REMOVED-CONSTRUCTS-LEDGER.txt for the
# canonical statement). An assertion named in XFAIL below is expected to FAIL, for the
# stated reason. The gate diffs expectation against reality in BOTH directions:
#
#   an XFAIL assertion that PASSES  -> FAIL ("accidentally fixed — delete the entry")
#   any other assertion that FAILS  -> FAIL (an ordinary regression)
#
# The first direction is the one a skip-list structurally cannot see, and it is why
# this is a ledger. Every entry needs a reason and an owning task.
#
# (empty — method_shadow_run's T-12 entry was deleted when the S2 inversion landed.)
XFAIL=''

set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
M="$ROOT/medaka"
FIX="$ROOT/test/native_fixtures"
[ -x "$M" ] || { echo "build ./medaka first: FORCE_EMITTER_REBUILD=1 make medaka"; exit 2; }

fail=0
xfail_ok=0        # ledgered failures that are still failing (as expected)
xfail_fixed=""    # ledgered failures that now PASS — the ledger is stale

is_xfail() { case " $XFAIL " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# ok <assertion-name> / bad <assertion-name> <detail> — route each verdict through the
# ledger so an accidental fix is as loud as a regression.
ok() {
  if is_xfail "$1"; then
    xfail_fixed="$xfail_fixed $1"
    echo "XPASS $1 — ledgered as failing, but it PASSES now"
  else
    echo "ok   $1"
  fi
}
bad() {
  if is_xfail "$1"; then
    xfail_ok=$((xfail_ok + 1))
    echo "xfail $1 (known — see the EXPECTED-FAILURE ledger in this file)"
  else
    echo "FAIL $1: $2"; fail=$((fail + 1))
  fi
}

# #2: located error at the `!=` column with the hint.
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/bangeq_error.mdk" 2>&1)"
case "$out" in
  *':7: unexpected `!=`; did you mean `/=`?'*)
    ok bangeq_error ;;
  *) bad bangeq_error "got [$out]" ;;
esac

# #3: multiline let RHS + if/then/else checks cleanly (exit 0).
perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/let_multiline_rhs_if.mdk" >/dev/null 2>&1
if [ $? -eq 0 ]; then
  ok let_multiline_rhs_if
else
  bad let_multiline_rhs_if "check returned non-zero"
fi

# method-name shadow (facet 1): a user top-level fn shadowing a prelude interface
# method (`eq`/`gt`) with applied-type params must `check` cleanly (exit 0).  The
# flat single-file path used to flatten core+user and let the user scheme shadow
# the method in core's own prop/`neq` bodies → spurious "List Int vs Int".  The
# oracle accepts it (method-marks the prop ref), so this is NATIVE-only assurance.
perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/method_shadow_check.mdk" >/dev/null 2>&1
if [ $? -eq 0 ]; then
  ok method_shadow_check
else
  bad method_shadow_check "check returned non-zero"
fi

# method-name shadow (facet 2): a DIRECT call to the user's shadowing `eq` must
# resolve to the USER's definition on the EVAL path (run), matching build + the
# oracle, even though `List Int` HAS an `Eq` impl (the eval path used to arg-stamp
# the `Eq (List a)` impl → False; the user's `eq` returns True).
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" run --engine=eval "$FIX/method_shadow_run.mdk" 2>&1)"
case "$out" in
  True) ok method_shadow_run ;;
  *) bad method_shadow_run "expected True, got [$out]" ;;
esac

# #62: `record` as a MODULE name (`import record.*`).  This fixture directory
# existed for months with NO assertion referencing it — it was blocked on the
# removed-keyword diagnostic firing on the bare token regardless of position,
# so wiring it up would only have pinned the bug.  Freeing the word unblocked
# it, so it is live now: the import must resolve and the program must run.
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" run "$FIX/keyword_import_record/main.mdk" 2>&1)"
case "$out" in
  "hello from record module") ok keyword_import_record ;;
  *) bad keyword_import_record "expected 'hello from record module', got [$out]" ;;
esac

# inline-let missing-in: located error at the `let` keyword with a hint.
# Before the fix, native reported 2:0 ("if" line) with no hint.
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/inline_let_missing_in.mdk" 2>&1)"
case "$out" in
  *'inline `let` requires `in`'*)
    ok inline_let_missing_in ;;
  *) bad inline_let_missing_in "got [$out]" ;;
esac

# arrayBlit + arraySetUnsafe in native interpreter: Vector.pushInPlace triggers both.
# Before the fix: "unbound identifier: arrayBlit" on the 3rd push (first grow).
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" run "$FIX/vector_push.mdk" 2>&1)"
case "$out" in
  ok) ok vector_push ;;
  *) bad vector_push "expected 'ok', got [$out]" ;;
esac

# PARSE-ERROR-LOCATION Stage 1 (caret) + Stage 2 (foreign-syntax hints).
# Each foreign-syntax mistake is located (dodging the old `1:0` collapse) with a
# beginner-grade hint, rendered through the shared caret block (a `^` line).

# Stage 2: C-style brace block on `if` — located at the `{` (col 15) with the hint,
# AND the Stage-1 caret block (the `^` line proves the snippet renderer fired).
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/brace_block_if.mdk" 2>&1)"
case "$out" in
  *':1:15: Medaka has no `{ ... }` blocks'*'^'*)
    ok brace_block_if ;;
  *) bad brace_block_if "got [$out]" ;;
esac

# Stage 2: `for` loop — located at the `for` keyword with the recursion hint.
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/for_loop.mdk" 2>&1)"
case "$out" in
  *'Medaka has no `for` loops'*) ok for_loop ;;
  *) bad for_loop "got [$out]" ;;
esac

# Stage 2: `def` function header — located at the `def` keyword with the hint.
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/def_keyword.mdk" 2>&1)"
case "$out" in
  *':1:0: Medaka has no `def`'*) ok def_keyword ;;
  *) bad def_keyword "got [$out]" ;;
esac

# Stage 2: `/* … */` block comment — located at the `/` with the `{- -}`/`--` hint.
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/block_comment.mdk" 2>&1)"
case "$out" in
  *'Medaka has no `/* ... */` comments'*)
    ok block_comment ;;
  *) bad block_comment "got [$out]" ;;
esac

# Stage 2: trailing `;` statement terminator — located at the `;` with the hint.
out="$(perl -e 'alarm 30; exec @ARGV or die qq(exec: $!)' -- "$M" check "$FIX/semicolon_stmt.mdk" 2>&1)"
case "$out" in
  *'Medaka has no statement terminator `;`'*)
    ok semicolon_stmt ;;
  *) bad semicolon_stmt "got [$out]" ;;
esac

# EFFECTS-SEMANTICS §8: a file extern receives the authority granted at each use,
# and that argument cannot change a value the program computes — so `run` and a
# built binary print the same thing for every shape a grant reaches a call through.
# Each case runs in its own directory, whose `cfg/a.txt` holds `granted`.
GRANTS="$FIX/authority_grants"
grant_case() {
  out_run="$(cd "$GRANTS" && perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- "$M" run "$1.mdk" 2>&1)"
  bin="${TMPDIR:-/tmp}/medaka_grants_$$_$1"
  (cd "$GRANTS" && perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$M" build "$1.mdk" -o "$bin" >/dev/null 2>&1)
  out_build="$( (cd "$GRANTS" && "$bin") 2>&1)"
  rm -f "$bin" "$bin.ll"
  if [ "$out_run" = "$2" ] && [ "$out_build" = "$2" ]; then
    ok "grants_$1"
  else
    bad "grants_$1" "expected [$2], run printed [$out_run], build printed [$out_build]"
  fi
}
grant_case open_read "Ok granted"
grant_case wrappers "Ok [granted]
Ok granted
[Ok granted]"
grant_case value_uses "Ok granted
Ok granted"
grant_case existential_delay "Ok granted
Ok granted
Ok granted"
grant_case method "Ok granted
Ok grantedgranted
Ok granted
Ok (echo cfg/a.txt)
Ok granted
[Ok granted]"
grant_case aliased_method "Ok granted
Ok grantedgranted
Ok granted
Ok (echo cfg/a.txt)"
grant_case partial_write "Ok ()
Ok x
Ok ()"

# EFFECTS-SEMANTICS §7: the runtime refuses a path whose canonical form lies
# outside every element of its grant, the same way under `run` and in a built
# binary.  Each engine runs in a fresh copy of one tree: a granted `cfg/`, a secret
# beside it, symlinks out of and into `cfg/`, a dangling symlink whose target lies
# outside, a symlink standing for `cfg/`, and `other/cfg/` for a changed working
# directory.  After each run, nothing the refusals guard may have been created,
# moved or removed.
CONFINE="$FIX/confinement"
# Whether the file system takes a name that is not UTF-8.  APFS does not.
lossy_ok=1
lossy_probe="${TMPDIR:-/tmp}/medaka_lossy_probe_$$"
if ! mkdir -p "$lossy_probe/plain" 2>/dev/null; then
  bad confine_lossy_probe "no directory can be made under ${TMPDIR:-/tmp}"
elif ! mkdir "$lossy_probe/$(printf '\376')" 2>/dev/null; then
  lossy_ok=0
fi
rm -rf "$lossy_probe"
confine_tree() {
  rm -rf "$1"
  mkdir -p "$1/cfg/sub" "$1/outdir/sub" "$1/other/cfg" "$1/data"
  printf 'top secret' > "$1/secret.txt"
  printf 'granted' > "$1/cfg/a.txt"
  printf 'other granted' > "$1/other/cfg/a.txt"
  ln -s ../secret.txt "$1/cfg/out"
  ln -s cfg/a.txt "$1/inlink"
  ln -s ../newsecret.txt "$1/cfg/dangling"
  ln -s cfg "$1/link"
  ln -s ../outdir/sub "$1/cfg/link"
  printf 'outside' > "$1/outdir/sub/a.txt"
  # Two directories whose names are the bytes FE and FF, not UTF-8, each behind a
  # symlink in lossy/w (lossy_names).  A file system that takes only UTF-8
  # names has no such tree, and the cases that read it are not run there.
  [ "$lossy_ok" -eq 1 ] || return 0
  fe="$(printf '\376')"
  ff="$(printf '\377')"
  mkdir -p "$1/lossy/w" "$1/lossy/$fe" "$1/lossy/$ff"
  printf 'granted' > "$1/lossy/$fe/ok.txt"
  printf 'top secret' > "$1/lossy/$ff/secret.txt"
  ln -s "../$fe" "$1/lossy/w/g"
  ln -s "../$ff" "$1/lossy/w/s"
  # In lossy/in, a link `t` to a link named by the byte FE, which leads out,
  # beside a directory named U+FFFD, the text that name has to an engine that
  # reads a link's target as UTF-8 (lossy_link).
  fffd="$(printf '\357\277\275')"
  mkdir -p "$1/lossy/in/$fffd"
  ln -s ../../cfg/sub "$1/lossy/in/$fe"
  ln -s "$fe" "$1/lossy/in/t"
}
# long_tree <dir>: a tree where a short path names a place whose own path is
# longer than the system reads (long_place).  In <dir>/in each `h` is a link
# three long-named directories down, and six of them lead to a file `kept`
# and a link `out` to <dir>/secret.txt.  <dir>/s is a link to a directory
# whose path is 196 bytes short of the limit, where a 254-byte name, a link to
# that file too, has a longer one.  <dir>/in/long is a link to in/d whose
# target, padded with `./`, is 60 bytes short of the limit.  perl makes it: a
# shell's `cd` refuses a directory that deep.
long_tree() {
  mkdir -p "$1/in"
  printf 'long secret' > "$1/secret.txt"
  perl -e '
    use Cwd;
    my ($root, $limit) = @ARGV;
    my $d = "0" x 250;
    chdir "$root/in" or die "in: $!";
    my $up = "..";
    for (1 .. 6) {
      mkdir $_ or die "mkdir: $!" for $d, "$d/$d", "$d/$d/$d";
      symlink "$d/$d/$d", "h" or die "link: $!";
      chdir "$d/$d/$d" or die "chdir: $!";
      $up .= "/../../..";
    }
    open my $kept, ">", "kept" or die "kept: $!";
    print $kept "kept";
    close $kept;
    symlink "$up/secret.txt", "out" or die "out: $!";
    chdir $root or die "root: $!";
    mkdir $_ or die "mkdir: $!" for "in/d", "in/d/e";
    open my $g, ">", "in/d/g" or die "g: $!";
    print $g "g";
    close $g;
    symlink "./" x (($limit - 62) / 2) . "d", "in/long" or die "long: $!";
    my $left = $limit - 196 - length(Cwd::realpath("."));
    my ($chain, $back) = ("", "");
    while ($left > 0) {
      my $n = $left > 201 ? 200 : $left - 1;
      $n-- if $left - $n - 1 == 1;
      my $name = "0" x $n;
      mkdir $name or die "mkdir: $!";
      chdir $name or die "chdir: $!";
      $chain .= "$name/";
      $back .= "../";
      $left -= $n + 1;
    }
    symlink "${back}secret.txt", "app-$d" or die "app: $!";
    chdir $root or die "root: $!";
    symlink $chain, "s" or die "s: $!";
  ' "$1" "$(getconf PATH_MAX /)"
}
# The tree `dangling_reads` and `dangling_moved` act in, under <dir>: links in
# `in/` to nothing beside them, to each other, into a directory that is not
# there and out of `in/`, and links to nothing beside `in/` that exact grants
# name.
dangling_tree() {
  mkdir -p "$1/in" "$1/outside"
  echo real > "$1/outside/real.txt"
  ln -s nowhere "$1/in/inside"
  ln -s inside "$1/in/chain"
  ln -s missing/x "$1/in/nodir"
  ln -s ../outside/nothing "$1/in/out"
  ln -s ../outside/real.txt "$1/in/real"
  ln -s out "$1/in/chainout"
  ln -s loop "$1/in/loop"
  ln -s loop "$1/loop"
  ln -s outside/real.txt/x "$1/thru"
  ln -s later.txt "$1/exact"
  ln -s wnowhere "$1/wexact"
  for n in 1 2 3 4; do ln -s "gone$n" "$1/m$n"; done
  ln -s missing/x "$1/a1"
  ln -s missing/y "$1/a2"
  for n in 1 2; do
    mkdir "$1/sub$n"
    echo t > "$1/sub$n/t"
    ln -s "sub$n/t" "$1/s$n"
    ln -s "made$n" "$1/c$n"
  done
  ln -s inner/ "$1/a6"
  ln -s gone "$1/inner"
  ln -s gone5/ "$1/a5"
}
# The tree `spellings` acts in, under <dir>: <column><spelling>/<kind>/ holds
# the entry `x` of that kind (nothing, a directory, a directory that holds
# something, a file, a link to each, a link to nothing) and what a call on it
# needs beside it.  Each column has a copy for each spelling, so that no call
# sees what another changed.
spelt_tree() {
  mkdir -p "$1/kinds"
  for kind in absent dir full file ldir lfile dangling; do
    mkdir -p "$1/kinds/$kind/srcdir" "$1/kinds/$kind/other"
    : > "$1/kinds/$kind/src"
  done
  mkdir "$1/kinds/dir/x" "$1/kinds/full/x" "$1/kinds/full/x/in" "$1/kinds/ldir/d"
  : > "$1/kinds/file/x"
  : > "$1/kinds/lfile/f"
  ln -s d "$1/kinds/ldir/x"
  ln -s f "$1/kinds/lfile/x"
  ln -s nowhere "$1/kinds/dangling/x"
  for column in mk rmd unl from tof tod sym new ask; do
    for spelling in 0 1 2 3 4 5 6; do
      cp -R -P "$1/kinds" "$1/$column$spelling"
    done
  done
  rm -rf "$1/kinds"
}
# walk_tree <dir>: three trees to walk (walk_root).  `ok` holds a link to a
# file in it, `outf` a link to a file outside it, two levels down, and `outd`
# a link to a directory outside it.  `absin` holds a link to a file in it,
# written as an absolute path.
walk_tree() {
  mkdir -p "$1/ok/sub" "$1/outf/sub" "$1/outd" "$1/absin"
  printf a > "$1/ok/a.txt"
  printf b > "$1/ok/sub/b.txt"
  ln -s ../a.txt "$1/ok/sub/inlink"
  printf x > "$1/outf/x.txt"
  ln -s ../../../secret.txt "$1/outf/sub/leak"
  printf x > "$1/outd/x.txt"
  ln -s ../../outdir/sub "$1/outd/away"
  printf x > "$1/absin/x.txt"
  ln -s "$1/absin/x.txt" "$1/absin/l"
}
confine_untouched() {
  for f in newsecret.txt new.txt pwned.txt x.txt outdir/stolen.txt outdir/sub/stolen.txt cfg/stolen.txt; do
    [ -e "$1/$f" ] && { echo "$f was created"; return; }
  done
  [ -f "$1/secret.txt" ] && [ -L "$1/inlink" ] || echo "an entry outside cfg/ was removed"
  [ "$(cat "$1/secret.txt")" = 'top secret' ] || echo "secret.txt was rewritten"
  [ "$(cat "$1/outdir/sub/a.txt")" = outside ] || echo "outdir/sub/a.txt was removed or rewritten"
}
# The wasmgc/node engine: the host confines a wasm build's file operations
# (playground/medaka_host.mjs), so every fixture whose file externs wasm lowers
# runs there too, with the same expected output.  It needs the wasm emitter
# (test/wasm/build_wasm_oracle.sh) and node; without them the arm is reported
# NOT RUN, and with MEDAKA_REQUIRE_WASM=1 that is a failure.
CONFINE_WASM=' tail_grant_shapes tail_grant_methods tail_grant_own tail_grant_count spellings dangling_reads dangling_moved link_above link_returns pattern_repointed slash_entry system_answers late_answers proc_calls long_place own_directory method_returns_function method_body_once open_main async_main async_forced composed_slot called_at_row reentered_bound stored_slot slash_link rename_link planted_exact planted_dirs alias_method cwd join joined_recursion exists_panic dependency_method/main method_named_readfile/main bounded_recursion declared_bound_read fs_family append_file names paths make_dir remove_file remove_dir fsync file_mode write_file_mode shapes indexed_head user_file_labels pattern_binder grant_bound_joins declared_bound io_beside_bound lossy_names error_codes nul_names entry_exists exact_link stem_place lossy_link lossy_entry unsearched '
WASM_EMIT="${MEDAKA_WASM_EMITTER:-$ROOT/test/bin/wasm_emit_modules_main}"
wasm_ok=1
if [ ! -x "$WASM_EMIT" ] || ! command -v node >/dev/null 2>&1; then
  wasm_ok=0
  if [ "${MEDAKA_REQUIRE_WASM:-}" = 1 ]; then
    bad confine_wasm_arm "no wasm emitter at $WASM_EMIT, or no node"
  else
    echo "NOT RUN confine wasm arm: no wasm emitter at $WASM_EMIT, or no node"
  fi
fi
wasm_build() {
  (cd "$FIX" && MEDAKA_WASM_EMITTER="$WASM_EMIT" perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$M" build --target wasmgc/node "$1" -o "$2" >/dev/null 2>&1)
}
# confine_case <fixture> <dir to run from, relative to the tree> <stdout> [panic|native|interp] [stdout by text]
# A multi-module fixture is named by its entry, `<dir>/main`.
# With `interp`, the tree evaluator runs the fixture too.
# The fifth argument, when given, is what the engines that know a place by its
# text print, the tree evaluator and the wasm host.
# With `panic`, the run must exit nonzero with stderr naming the refusal of
# cfg/../secret.txt.
# `confine_as`, when set, is the command each engine is run by.
confine_as=''
confine_case() {
  tree="${TMPDIR:-/tmp}/medaka_confine_$$"
  bin="${TMPDIR:-/tmp}/medaka_confine_$$_$(printf '%s' "$1" | tr / _)"
  refusal='runtime error [E-PANIC]: cfg/../secret.txt is outside the granted authority ["cfg/*"]'
  (cd "$FIX" && perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$M" build "$CONFINE/$1.mdk" -o "$bin" >/dev/null 2>&1)
  detail=""
  engines='run build'
  [ "${4:-}" = native ] && engines=build
  [ "${4:-}" = interp ] && engines='run interp build'
  case "$CONFINE_WASM" in
    *" $1 "*) [ "$wasm_ok" -eq 1 ] && engines="$engines wasm" ;;
  esac
  case "$engines" in *wasm*) wasm_build "$CONFINE/$1.mdk" "$bin.wasm" ;; esac
  for engine in $engines; do
    confine_tree "$tree"
    [ "$1" = long_place ] && long_tree "$tree/long"
    [ "$1" = spellings ] && spelt_tree "$tree/sp"
    [ "$1" = walk_root ] && walk_tree "$tree/wk"
    case "$1" in dangling_*) dangling_tree "$tree/dl" ;; esac
    want="$3"
    case "$engine" in interp|wasm) want="${5:-$3}" ;; esac
    if [ "$engine" = run ]; then
      out="$(cd "$tree/$2" && perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- $confine_as "$M" run "$CONFINE/$1.mdk" 2>"$tree.err")"
    elif [ "$engine" = interp ]; then
      out="$(cd "$tree/$2" && perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- $confine_as "$M" run --engine=eval "$CONFINE/$1.mdk" 2>"$tree.err")"
    elif [ "$engine" = wasm ]; then
      out="$(cd "$tree/$2" && perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- $confine_as node "$ROOT/test/wasm/run.js" "$bin.wasm" 2>"$tree.err")"
    else
      out="$(cd "$tree/$2" && $confine_as "$bin" 2>"$tree.err")"
    fi
    status=$?
    err="$(cat "$tree.err")"
    [ "$out" = "$want" ] || detail="$detail $engine printed [$out];"
    if [ "${4:-}" = panic ]; then
      [ "$status" -ne 0 ] || detail="$detail $engine exited 0;"
      case "$err" in
        *"$refusal"*) ;;
        *) detail="$detail $engine stderr [$err];" ;;
      esac
    else
      [ "$status" -eq 0 ] || detail="$detail $engine exited $status [$err];"
    fi
    touched="$(confine_untouched "$tree")"
    [ -z "$touched" ] || detail="$detail $engine: $touched;"
  done
  rm -rf "$tree" "$tree.err" "$bin" "$bin.ll" "$bin.wasm"
  if [ -z "$detail" ]; then ok "confine_$1"; else bad "confine_$1" "$detail"; fi
}
outside='is outside the granted authority'
unresolved='cannot be resolved to a real path, so the granted authority'
# The system the cases run on.  The verdicts are the same on Linux and macOS,
# on every engine.  Three things differ, and a case they reach names its two
# answers.  macOS reads no path of 1024 bytes.  For a path that ends in `/`
# the runtime works the answer out itself, as Linux gives it, on both
# systems, where the tree evaluator and the wasm host hand the system the
# path: macOS follows a link before a `/`, so there a call the two make acts
# on the directory the link leads to, which is judged too, and macOS gives
# other codes for some calls that fail.
sys="$(uname -s)"
# The token a host Err opens with is the same on every engine.
confine_case error_codes . "missing: ENOENT
directory: EISDIR
make existing: EEXIST
refused: ENOTCAPABLE
wrote: Ok
not utf-8: EILSEQ"
# Native's own words for an operating-system error, which `Err (host)` hides elsewhere.
confine_case os_error_text . "read missing: ENOENT: cfg/absent.txt: No such file or directory
read directory: EISDIR: cfg/sub: Is a directory
write missing directory: ENOENT: cfg/absent/a.txt: No such file or directory
list missing: ENOENT: cfg/absent: No such file or directory
make existing: EEXIST: cfg/sub: File exists
remove missing: ENOENT: cfg/absent.txt: No such file or directory" interp
# `IO` beside a narrow file atom is the whole domain, so only the row without it bounds.
confine_case io_beside_bound . "main: Ok
declared: Ok
callback: Ok
stored: Ok
narrow: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]" interp
# The read-side twin of declared_bound, written with externs wasm lowers: nested
# bounds, a helper, a delayed and a stored callback, mode independence, and a
# bound re-entered by non-tail recursion.
confine_case declared_bound_read . "read: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
helper: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
inner: Ok
outer: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
delay: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
packed: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
read under write: Ok
write under write: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
write under read: Ok
3
restored: Ok"
# A bound written in an `Effect` index holds of the function stored at it, as a
# bound on a declared arrow does: a lambda at the constructor, a function bound
# first and packed afterwards, one passed through a generic helper, a record
# field, a combinator over the index, and the standard library's `Async`.  An
# unsigned `main` is bounded by the row it is inferred at, so a row with an open
# tail, which states no closed bound of its own, is held to the manifest's.
confine_case effect_index_bound . "boxed: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
boxed later: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
stored: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
held: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
async: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
combined: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
open arrow: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
open index: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
inside: Ok"
# A slot can get its shape after the function is met: a type variable a later
# argument settles, or the element type a literal's members and a cons's head
# are joined at.  The function is bound by the arrow the slot ends with, and a
# field written as a pun is such a slot.  A bound is placed on that function
# alone: a record that begins with it, a section's operand and an annotated
# parameter keep their own values.
bounded="Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]"
confine_case stored_slot . "main reads outside: Ok
pushed: $bounded
listed: $bounded
lambda listed: $bounded
consed: $bounded
arrayed: $bounded
chosen: $bounded
slotted: $bounded
placed: $bounded
punned: $bounded
all punned: $bounded
repunned: $bounded
copied
sectioned: Ok
annotated: Ok
inside: Ok" interp
confine_case declared_bound . "direct: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
dotdot: Err ENOTCAPABLE: cfg/link/../stolen.txt $outside [\"cfg/link/*\"]
helper: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
alias: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
read: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
inside: Ok
delay: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
delay alias: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
packed: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
method: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
union: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\", \"outdir/*\"]
explicit link: Ok
restored: Ok"
# The wasm engine runs it too: a non-tail call at this depth overflows its stack.
confine_case bounded_recursion . "True" native
# writeFile, rename, listDir and statFile: each refuses an escape in the mode native
# confines it in (rename both paths, the source first), and a bound a wide row cannot lift.
confine_case fs_family . "list cfg: Ok [a.txt, dangling, link, out, sub]
list sub: Ok []
list up: Err ENOTCAPABLE: cfg/../outdir $outside [\"cfg/*\"]
list link: Err ENOTCAPABLE: cfg/link $outside [\"cfg/*\"]
list absent: Err (host)
list file: Err (host)
stat file: Ok size=7 isDir=False isFile=True
stat dir: Ok size=- isDir=True isFile=False
stat inside link: Err ENOTCAPABLE: cfg/../inlink $outside [\"cfg/*\"]
stat up: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
stat link out: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
stat absent: Err (host)
write new: Ok
write inside: Ok
write up: Err ENOTCAPABLE: cfg/../new.txt $outside [\"cfg/*\"]
write link out: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
write dangling: Err ENOTCAPABLE: cfg/dangling $outside [\"cfg/*\"]
write dir: Err (host)
move: Ok
move back: Ok
move over: Ok
move absent: Err (host)
move dst out: Err ENOTCAPABLE: cfg/../outdir/stolen.txt $outside [\"cfg/*\"]
move src out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
move both out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
move symlink: Err (host)
move across: Ok
move across back: Ok
move across wrong way: Err ENOTCAPABLE: outdir/../secret.txt $outside [\"outdir/*\"]
after: Ok [b.txt]
bound move: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
bound write: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
bound list: Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"]
bound stat: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]"
# appendFile: the write mode of writeFile, the bound through a wide row, and an OS error.
confine_case append_file . "inside: Ok
inside read: Ok granted+x
new: Ok
new read: Ok +x
sub: Ok
up: Err ENOTCAPABLE: cfg/../outdir/stolen.txt $outside [\"cfg/*\"]
link out: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
dangling: Err ENOTCAPABLE: cfg/dangling $outside [\"cfg/*\"]
dir: Err (host)
absent dir: Err (host)
bound append: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]"
# makeDir confines in entry mode: a link as the last component is the entry, which
# exists already, so it is never made through.
confine_case make_dir . "make new: Ok
make inside new: Ok
make new again: Err (host)
make existing: Err (host)
make file: Err (host)
make up: Err ENOTCAPABLE: cfg/../outdir/stolen.txt $outside [\"cfg/*\"]
make link: Err (host)
make link out: Err (host)
make dangling: Err (host)
make absent parent: Err (host)
make through link: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
bound make: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]"
# removeFile and removeDir confine in entry mode: a link as the last component is the
# entry (removed, or ENOTDIR for rmdir), and a link before it is followed.
confine_case remove_file . "remove a: Ok
remove a again: Err (host)
remove up: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
remove link: Ok
remove dangling: Ok
remove dir: Err (host)
remove absent dir: Err (host)
remove through link: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
bound remove: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]"
confine_case remove_dir . "remove sub: Ok
remove sub again: Err (host)
remove file: Err (host)
remove link: Err (host)
remove up: Err ENOTCAPABLE: cfg/../outdir $outside [\"cfg/*\"]
remove absent: Err (host)
remove through link: Err ENOTCAPABLE: cfg/link/sub $outside [\"cfg/*\"]
bound remove: Err ENOTCAPABLE: cfg/link/sub $outside [\"cfg/*\"]"
# fsync follows its last component, as writeFile does, and flushes a directory too.
confine_case fsync . "flush file: Ok
flush dir: Ok
flush up: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
flush link out: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
flush dangling: Err ENOTCAPABLE: cfg/dangling $outside [\"cfg/*\"]
flush absent: Err (host)
flush through link: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
bound flush: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]"
# fileMode follows its last component, as statFile does; the bits themselves are the
# umask's, so a success prints only that they lie in 0 to 4095.
confine_case file_mode . "mode file: Ok in range
mode dir: Ok in range
mode inside link: Err ENOTCAPABLE: cfg/../inlink $outside [\"cfg/*\"]
mode up: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
mode link out: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
mode dangling: Err ENOTCAPABLE: cfg/dangling $outside [\"cfg/*\"]
mode absent: Err (host)
mode through link: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
bound mode: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]"
# writeFileMode writes as writeFile does, and leaves the file at exactly the mode given.
confine_case write_file_mode . "new: Ok
new mode: Ok 384
overwrite: Ok
overwrite mode: Ok 420
inside sub: Ok
up: Err ENOTCAPABLE: cfg/../new2.txt $outside [\"cfg/*\"]
link out: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
dangling: Err ENOTCAPABLE: cfg/dangling $outside [\"cfg/*\"]
dir: Err (host)
absent dir: Err (host)
through link: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
bound write: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]"
confine_case user_file_labels . "Ok granted
Ok ()"
confine_case grant_bound_joins . "Ok ()
Ok ()
Ok ()"
# A container cannot acquire a new physical file bound by covariance, and
# neither can a function's parameter (parameter_slot). The diagnostic must
# reach all three production verbs before any file is opened.
for fixture in nested_value nested_widen aggregate_widen compose recursive_aggregate nested_scope polymorphic_container parameter_slot; do
  detail=""
  for verb in check run build; do
    tree="${TMPDIR:-/tmp}/medaka_confine_reject_$$"
    confine_tree "$tree"
    src="$CONFINE/reject_$fixture.mdk"
    out="$(cd "$tree" && "$M" "$verb" --json "$src" 2>&1)"
    status=$?
    [ "$status" -ne 0 ] || detail="$detail $verb accepted;"
    case "$out" in
      *'"code":"T-FILE-BOUND-VALUE"'*) ;;
      *) detail="$detail $verb missing container-bound diagnostic [$out];" ;;
    esac
    [ -z "$(find "$tree/outdir" -type f ! -name a.txt -print)" ] || detail="$detail $verb wrote outside cfg/;"
    rm -rf "$tree"
  done
  if [ -z "$detail" ]; then ok "confine_reject_$fixture"; else bad "confine_reject_$fixture" "$detail"; fi
done
confine_case paths . "dotdot first: Err ENOTCAPABLE: cfg/../cfg/a.txt $outside [\"cfg/*\"]
dotdot middle in: Ok
dotdot middle out: Err ENOTCAPABLE: cfg/sub/../../secret.txt $outside [\"cfg/*\"]
dotdot last out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
symlink out: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
symlink in: Err ENOTCAPABLE: cfg/../inlink $outside [\"cfg/*\"]
new file: Ok
new file read: Ok
new dir: Ok
new file out: Err ENOTCAPABLE: cfg/../new.txt $outside [\"cfg/*\"]
dangling: Err ENOTCAPABLE: cfg/dangling $outside [\"cfg/*\"]
dotdot in absent tail: Err ENOTCAPABLE: cfg/nodir/../../x.txt $outside [\"cfg/*\"]
remove outside link: Err ENOTCAPABLE: cfg/../inlink $outside [\"cfg/*\"]
remove inside link: Ok
rename dst out: Err ENOTCAPABLE: cfg/../outdir/stolen.txt $outside [\"cfg/*\"]
rename src out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
rename inside: Ok
absolute in: Ok
absolute out: Err ENOTCAPABLE: /dev/../etc/passwd $outside [\"/dev/*\"]
absent element in: Err (host)
absent element out: Err ENOTCAPABLE: nowhere/../secret.txt $outside [\"nowhere/*\"]
element symlink in: Ok
element symlink out: Err ENOTCAPABLE: link/../secret.txt $outside [\"link/*\"]
element dotdot in: Ok
element dotdot out: Err ENOTCAPABLE: cfg/sub/../../secret.txt $outside [\"cfg/sub/../*\"]"
# A path with an embedded NUL is refused with an Err before the grant is judged and
# before any system call, so nothing is created or read through its prefix: newsecret.txt
# (cfg/dangling's absent target) stays absent, and "dangling" alone, which holds no NUL,
# is still refused by the grant.
confine_case nul_names . "dangling: Refused
dangling nul: Err (host)
dangling nul text: Err (host)
dangling append: Err (host)
link out nul: Err (host)
up nul: Err (host)
up after nul: Err (host)
read link out nul: Err (host)
inside nul: Err (host)
read inside nul: Err (host)
read back: Err (host)
copy absent src, nul dst: EINVAL
copy outside src, nul dst: EINVAL
copy inside src, nul dst: EINVAL
rename absent src, nul dst: EINVAL
rename outside src, nul dst: EINVAL
rename inside src, nul dst: EINVAL"
# A name that is no path is refused the same way: a variable under `run` and in a
# built binary, a program, an argument and a host in a built binary.
confine_case nul_env_name . "True
None"
confine_case nul_host_names . "program: EINVAL
argument: EINVAL
batch program: [EINVAL, EINVAL]
batch argument: [EINVAL, Ok]
resolve: EINVAL
connect: EINVAL
connect start: EINVAL
listen: EINVAL" native
confine_case shapes . "handle: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
wrapper: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
isDir: Err ENOTCAPABLE: cfg/../outdir $outside [\"cfg/*\"]
app: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
list: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
ref: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
local: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
delay: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
existential: Ok
method: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
poly: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
partial method: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
partial write: Err ENOTCAPABLE: cfg/../pwned.txt $outside [\"cfg/*\"]"
confine_case cwd other "Ok (other granted)
Err (ENOTCAPABLE: cfg/../../cfg/a.txt $outside [\"cfg/*\"])"
confine_case join . "Ok (top secret)
Ok granted
Err (ENOTCAPABLE: outdir/../secret.txt $outside [\"cfg/a.txt\", \"outdir/*\"])"
confine_case joined_recursion . "Ok granted
Err (ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"])
Err (ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\", \"cfg/a.txt\"])
Ok (top secret)
Ok granted" interp
confine_case exists_panic . "True" panic
confine_case entry_exists . "True
True
True
False
True" panic
confine_case exact_link . "is a link: Ok True
points at: Ok \"../secret.txt\"
dangling is a link: Ok True
dangling is present: True
remove dangling: Ok
remove link: Ok
link is present: False"
# A trailing `/` or `.` makes the system follow the link before it, so the
# path is judged by where it leads.
confine_case slash_link . "mode link/: Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"]
mode link/.: Err ENOTCAPABLE: cfg/link/. $outside [\"cfg/*\"]
is link link/: Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"]
points at link/: Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"]
make dir link/: Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"]
target's mode unchanged: True
is link link: Ok True
mode sub/: Ok" interp
# A call on an entry whose path ends in `/` is judged by what the path leads
# to and by the entry it is made on.  A link is not the directory it leads
# to, so an authority spelt through a link admits no call on the link's own
# name with a `/` after it.  On macOS the two engines that hand the system
# the path remove the directory cfg/ld leads to, which cfg/* admits, and the
# link then has no target.
slash_ports=""
[ "$sys" = Darwin ] && slash_ports="plant: Ok
a pattern through a link, its directory: Err ENOTCAPABLE: link/ $outside [\"cfg/*\", \"link/*\"], Err ENOTCAPABLE: link/ $outside [\"cfg/*\", \"link/*\"]
a pattern through a link, a name beneath: Ok, Ok
a link to a directory inside: Err EEXIST, Ok
a link that leads out: Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"], Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"]
an exact element that ends in a slash: Err ENOTCAPABLE: cfg/ld/ $unresolved [\"cfg/*\", \"link/*\"] cannot admit it, Err ENOTCAPABLE: cfg/ld/ $unresolved [\"cfg/*\", \"link/*\"] cannot admit it
an exact element that is the name: Err EEXIST, Err ENOTDIR"
confine_case slash_entry . "plant: Ok
a pattern through a link, its directory: Err ENOTCAPABLE: link/ $outside [\"cfg/*\", \"link/*\"], Err ENOTCAPABLE: link/ $outside [\"cfg/*\", \"link/*\"]
a pattern through a link, a name beneath: Ok, Ok
a link to a directory inside: Err EEXIST, Err ENOTDIR
a link that leads out: Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"], Err ENOTCAPABLE: cfg/link/ $outside [\"cfg/*\"]
an exact element that ends in a slash: Err ENOTCAPABLE: cfg/ld/ $outside [\"cfg/ld/\"], Err ENOTCAPABLE: cfg/ld/ $outside [\"cfg/ld/\"]
an exact element that is the name: Err EEXIST, Err ENOTDIR" interp "$slash_ports"
# What a call held to a place answers where the system has said something
# before the place is reached.  A path that ends in `/` after a link the walk
# cannot follow is the walk's failure for every call, where Linux answers
# some without following the link: no engine makes the call, since a system
# that follows a link before a `/` may follow what the walk gave up on.  A
# link with an empty target is made by no path.  Both paths of a move are
# judged before either is answered for, and then the source is.  A path of
# 4096 bytes is read by no call, and is refused first where it leads out;
# macOS reads none of 1024 bytes, so there the one of 4095 is not read either.
fits="Ok, Ok"
[ "$sys" = Darwin ] && fits="Err ENAMETOOLONG, Err ENAMETOOLONG"
confine_case system_answers . "plant: Ok, Ok, Ok
a link to itself: Err ELOOP, Err ELOOP, Err ELOOP, Err ELOOP, Err ELOOP
a link into a missing directory: Err ENOENT, Err ENOENT, Err ENOENT, Err ENOENT, Err ENOENT
a link through a file: Err ENOTDIR, Err ENOTDIR, Err ENOTDIR, Err ENOTDIR, Err ENOTDIR
a link to itself, moved: Err ELOOP
an empty target, in a file: Err ENOENT
an empty target, at a name: Err ENOENT
an empty target, at a path of 4096 bytes: Err ENOENT
an absent source, into a file: Err ENOENT
a link, into a file: Err ENOTCAPABLE
a directory, into a file: Err ENOTDIR
out of a file, to a link that leads out: Err ENOTCAPABLE
out of a file, into a directory: Err ENOTDIR
a path of 4095 bytes: $fits
a path of 4096 bytes: Err ENAMETOOLONG, Err ENAMETOOLONG
a longer path that leads out: Err ENOTCAPABLE, Err ENOTCAPABLE" interp
# A stream opened for writing by a path that names a directory by its
# spelling, or through a link whose target does: the fixture prints the
# answers under a bound and with none, and they are Linux's, which the
# runtime gives on macOS too.  The tree evaluator hands the system the path,
# and macOS answers it otherwise.  The wasm host has no streams.
stream_eval=""
[ "$sys" = Darwin ] && stream_eval='plant: Ok, Ok, Ok, Ok
under a bound: ["ENOTDIR", "ENOTDIR", "ENOTDIR", "ENOTDIR", "EISDIR", "EISDIR", "ENOENT", "ENOENT", "ENOTDIR", "ENOTDIR"]
with no bound: ["ENOTDIR", "ENOTDIR", "ENOTDIR", "ENOTDIR", "EISDIR", "EISDIR", "ENOENT", "ENOENT", "ENOTDIR", "ENOTDIR"]'
confine_case stream_spelt . 'plant: Ok, Ok, Ok, Ok
under a bound: ["EISDIR", "ENOTDIR", "ENOTDIR", "ENOTDIR", "EISDIR", "EISDIR", "EISDIR", "ENOENT", "EISDIR", "ENOTDIR"]
with no bound: ["EISDIR", "ENOTDIR", "ENOTDIR", "ENOTDIR", "EISDIR", "EISDIR", "EISDIR", "ENOENT", "EISDIR", "ENOTDIR"]' interp "$stream_eval"
# `rename` moves no link, and `renameLink`, which performs `FileLink`, moves
# nothing else.  The wasm host has no `renameLink`, so only the first runs there.
confine_case rename_link . "rename a link: Err ENOTCAPABLE: cfg/link is a symbolic link, which rename does not move; renameLink moves one
link is a link: Ok True
rename a file: Ok" interp
confine_case link_moves . "move a file: Err EINVAL: cfg/a.txt: Invalid argument
move a link out: Err ENOTCAPABLE: cfg/../outdir/stolen.txt $outside [\"cfg/*\"]
move a link: Ok
moved is a link: Ok True
rename onto a link: Ok
moved is a link: Ok False" interp
# A link the program plants at a name one of its own bounds is spelled through
# does not move the bound: the bound names what its elements named when it was
# entered, and for `main` that is when the program started.
confine_case planted_exact . "link: Ok
write: Err ENOTCAPABLE: data/out.txt $outside [\"data/d\", \"data/d/a.txt\", \"data/out.txt\"]
read: Err ENOTCAPABLE: data/out.txt $outside [\"data/out.txt\"]
dir link: Ok
entry beneath: Err ENOTCAPABLE: data/d/a.txt $outside [\"data/d\", \"data/d/a.txt\", \"data/out.txt\"]" interp
confine_case planted_dirs . "own link: Ok
own write: Err ENOTCAPABLE: fresh/stolen.txt $outside [\"fresh/*\"]
inner link: Ok
inner read: Err ENOTCAPABLE: data/in/a.txt $outside [\"data/in/*\"]
above link: Ok
above read: Err ENOTCAPABLE: data/up/in/a.txt $outside [\"data/up/in/*\"]" interp
# Each call on an entry, and each that asks what a file is, for each way a
# path spells its last name and each kind of thing the name is: the answers
# are the system's for that path (spellings.expected), but for a write through
# a link with no target where the spelling has it followed, and for `rename` of
# a link, which are refusals.  The table holds Linux's answers, so the case runs on Linux.
# macOS was measured once (docs/design/HOST-AUTHORITY-DESIGN.md §14, stage 3):
# the runtime differs from the table in three codes (removing a directory as
# a file, moving a name `.` or `..`, the mode of a link, which macOS can
# set), and the two engines that hand the system the path differ from the
# runtime in the rows whose path ends in `/`.
if [ "$sys" = Linux ]; then
  confine_case spellings . "$(cat "$CONFINE/spellings.expected")" interp
  # Answers the system gives late.  A path longer than the system reads is
  # judged by the place it names before its length is answered for.  A
  # source of a move that ends in `/` and is a link to a directory is ENOTDIR
  # after the system's answers for the destination; one that leads to a file
  # is ENOTDIR when the source is looked at.  canonicalizePath answers for
  # the names of a path too long to read before its length.
  confine_case late_answers . "plant: Ok
9000 slashes, to a place inside: Err ENAMETOOLONG, Err ENAMETOOLONG
9000 slashes, looked for: not there
9000 slashes, to a place outside: Err ENOTCAPABLE, Err ENOTCAPABLE
a link and a slash, onto a directory by itself: Err EBUSY
a link and a slash, into an absent directory: Err ENOENT
a link and a slash, to a path of 4096 bytes: Err ENAMETOOLONG
a link and a slash, to a name: Err ENOTDIR
a file and a slash, onto a directory by itself: Err ENOTDIR
canonical, 4096 bytes to an absent name: Err ENOENT
canonical, 4097 bytes through a file: Err ENOTDIR
canonical, 4097 bytes to a directory: Err ENAMETOOLONG" interp
  # A path through /proc keeps the check by canonical form, and a call on an
  # entry or one that asks what a file is holds what the path leads to while
  # it is judged.  /proc/self/cwd is the tree, so the calls reach cfg.  In the
  # last line the path as written leads into its bound and the entry the call
  # is made on is outside it: the hold's own judging refuses it, and the two
  # ports judge the entry as it does.
  proc="/proc/self/cwd/cfg"
  across="/proc/self/cwd/link"
  confine_case proc_calls . "a directory, made and removed: Ok, Ok
a directory, through a link out: Err ENOTCAPABLE: $proc/link/new $outside [\"$proc/*\", \"$across/*\"], Err ENOTCAPABLE: $proc/link/new $outside [\"$proc/*\", \"$across/*\"]
a file, moved: Ok
a file, moved out through a link: Err ENOTCAPABLE: $proc/link/stolen.txt $outside [\"$proc/*\", \"$across/*\"]
a file, removed: Ok
a file outside, removed through a link: Err ENOTCAPABLE: $proc/link/a.txt $outside [\"$proc/*\", \"$across/*\"]
a link, asked about: Ok True
a name through a link out, asked about: Err ENOTCAPABLE: $proc/link/a.txt $outside [\"$proc/*\"]
a mode, read: Ok
a mode, read through a link out: Err ENOTCAPABLE: $proc/out $outside [\"$proc/*\"]
a mode, set: Ok
a mode, set through a link out: Err ENOTCAPABLE: $proc/link/a.txt $outside [\"$proc/*\", \"$across/*\"]
a bound through a link, a directory made and removed: Ok, Ok
a bound through a link, the link and a slash: Err ENOTCAPABLE: $across/ $outside [\"$proc/*\", \"$across/*\"], Err ENOTCAPABLE: $across/ $outside [\"$proc/*\", \"$across/*\"]" interp
fi
# A link at a name a stem admits is an entry the pattern admits and is never
# followed, so other.txt, which the link leads to, is neither read nor written.
confine_case stem_place . "build: [Ok, Ok, Ok, Ok, Ok, Ok]
beneath a name: Ok
absent name: Err (host)
through a link: Err ENOTCAPABLE: data/app-current/log.txt $outside [\"data/app-*\"]
a link to a file: Err ENOTCAPABLE: data/app-alias $outside [\"data/app-*\"]
the link itself: Ok
leaves the name: Err ENOTCAPABLE: data/app-1/../other.txt $outside [\"data/app-*\"]
leaves and returns: Err ENOTCAPABLE: data/app-1/../app-1/log.txt $outside [\"data/app-*\"]
stays beneath: Ok
new name: Ok
write at a link: Err ENOTCAPABLE: data/app-alias $outside [\"data/app-*\"]
remove the link: Ok
a name too long, before a refusal: Err (host)
other.txt holds: other" interp
# Entering a bound that is already in force changes nothing: it still names the
# directory its link led to first, so a path through the link, which leads
# elsewhere by now, is refused by that bound.  The same bound entered with no
# such bound in force names what the link names then and admits the path, and
# the refusal is then `main`'s, whose bound is as old as the run.
confine_case reentered_bound . "main reads: Ok
before: Ok
unlink: Ok
relink: Ok
in force: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/a.txt\", \"cfg/link/*\"]
entered again: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/a.txt\", \"cfg/link/*\"]" interp
# The entry is bounded by its manifest's file elements whatever `main`'s shape:
# a row written with an open tail, and an `Async` whose helpers have an open
# index, are held as a closed `main` is.
entry_bound="inside: Ok
read through the link: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
write through the link: Err ENOTCAPABLE: cfg/link/new.txt $outside [\"cfg/*\"]"
confine_case open_main . "$entry_bound" interp
# A composition passes its first function's result to its second with no
# expression of its own; the function it returns is still bound by the slot.
slot_refusal="Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]"
confine_case composed_slot . "inside: Ok
direct: $slot_refusal
forward: $slot_refusal
backward: $slot_refusal
chained: $slot_refusal
lambda: $slot_refusal
piped: $slot_refusal" interp
# A call runs inside the bound of the row it is called at, so a function stored
# before a caller chose that row is still held by it, and so is one whose row has
# a tail nobody instantiates.
confine_case called_at_row . "outer: Ok
own row: Ok
stored: $slot_refusal | Ok
partial: $slot_refusal | Ok
async: $slot_refusal | Ok
tail here: $slot_refusal
tail in a function: $slot_refusal
lambda: $slot_refusal
granted head: $slot_refusal
piped: $slot_refusal" interp
confine_case deep_recursion . "loop inside: Ok
loop outside: $slot_refusal
signed inside: Ok
signed outside: $slot_refusal
pair inside: Ok
pair outside: $slot_refusal
local inside: Ok
local outside: $slot_refusal"
confine_case async_main . "$entry_bound" interp
# A row `<A | e>` is bounded by A joined with what `e` stands for at the call,
# which each caller hands down, so the function's own read through cfg/link is
# refused whatever row it is called at.  A callback with the whole label leaves
# no bound to hand down (the last line).
join_refusal="Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\", \"other/*\"]"
confine_case tail_grant . "own: $slot_refusal | none
own, forwarded: $slot_refusal | none
own, other: $join_refusal | other granted
own, twice: $join_refusal | other granted
own, value: $join_refusal | other granted
own, applied: $join_refusal | other granted
mixed: $slot_refusal
mixed, other: $join_refusal
config: Err cfg/link/a.txt $outside [\"cfg/*\"]
local: $join_refusal | other granted
inside, other: granted | other granted
inside, forwarded: granted | other granted
whole callback: outside | other granted" interp
write_refusal="Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]"
confine_case tail_grant_shapes . "put: $write_refusal | none
put, other: $write_refusal | Ok
slot: $slot_refusal
both: $join_refusal | $write_refusal | Ok
pair: $join_refusal | Ok
local: $join_refusal | Ok | $slot_refusal | none
method: $join_refusal | Ok" interp
confine_case tail_grant_count . "direct: granted | other granted
forwarded: granted | other granted"
confine_case tail_grant_modules/main . "library caller: $join_refusal | other granted
importer caller: $join_refusal | other granted
importer caller, no callback read: $slot_refusal | none" interp
confine_case tail_grant_reduced . "alone: outside
closed row: granted | $slot_refusal
handed on: granted | outside
wrapped: granted | $slot_refusal + none" interp
# An interface's method takes the same grant: every body it can run is bounded.
confine_case tail_grant_methods . "method body: $join_refusal | other granted
method body, none: $slot_refusal | none
default body: $join_refusal | other granted
generic: $join_refusal | other granted
wrapped: $join_refusal | other granted
partial: [\"Err ENOTCAPABLE: cfg/link/a.txt $outside [\\\"cfg/*\\\"] | none\"]
narrow method: $join_refusal | other granted
narrow method, forwarded: $join_refusal | other granted
named, inside: granted | other granted
whole callback: outside | other granted" interp
# A function's call at a row with no tail runs inside the function's own elements,
# whatever its callback may reach; `lambda`, `mixed` and the second step of
# `steps` are the stated limit.
confine_case tail_grant_own . "own: $slot_refusal | other granted
own, IO: $slot_refusal | other granted
own, forwarded: $slot_refusal | other granted
inside: granted | other granted
named: granted
piped: $slot_refusal | other granted
local: $slot_refusal | other granted
clauses: $slot_refusal | other granted / $slot_refusal || other granted / other granted
put: $write_refusal | Ok
both: $slot_refusal | $write_refusal | other granted
lambda: granted | outside | other granted
method: $slot_refusal | other granted
mixed: outside | other granted
steps: $slot_refusal | outside | other granted" interp
# What forcing an `Async` main performs runs before the bound of its index.
confine_case async_forced . "forcing: Ok
driven inside: Ok
driven through the link: Err ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]" interp
confine_case group_member . "member: $slot_refusal
signed member: $slot_refusal
returned: $slot_refusal
composed: $slot_refusal" interp
confine_case nullary_method . "outer: Ok
own write: Ok ()
impl: $slot_refusal
write: Err ENOTCAPABLE: cfg/link/stolen.txt $outside [\"cfg/*\"]
default: $slot_refusal
signed: $slot_refusal
unsigned: $slot_refusal
inside: 0" interp
confine_case given_away . "outer: Ok
tuple: $slot_refusal
matched: $slot_refusal
list: $slot_refusal
ref: $slot_refusal
ref write: $slot_refusal
record: $slot_refusal
through: $slot_refusal
loop: $slot_refusal
state loop: $slot_refusal
applied: $slot_refusal
composed: $slot_refusal
made: $slot_refusal
joined: $slot_refusal
clauses: $slot_refusal
closed: $slot_refusal"
confine_case made_at_row . "constrained: $slot_refusal
method: $slot_refusal
default: $slot_refusal
shadow: $slot_refusal
two tails: $slot_refusal
two named: $slot_refusal
named: $slot_refusal
composed: $slot_refusal
composed back: $slot_refusal
piped: $slot_refusal
field: $slot_refusal
chosen: $slot_refusal
chosen inside: Ok
count: Ok"
confine_case guarded_bound . "inferred: Ok Ok
written: Ok Ok Ok
refused: $slot_refusal
pattern: Ok
in guard: guard ENOTCAPABLE: cfg/link/a.txt $outside [\"cfg/*\"]
in where: $slot_refusal
after where: next
returned: $slot_refusal
returned next: Ok Ok
method: $slot_refusal
method next: Ok"
confine_case bound_order . "bounded: 1
bounded: 101
plain: 101
both: 402
piped: 101
head: 101
annotated: 101
piped head: 101
literal: 101
operator: 1" interp
confine_case local_function_first . "other granted
other granted" interp
confine_case stream_refusal . '("ENOTCAPABLE", "ENOTCAPABLE")'
confine_case open_stream_relinked . 'moved: ["Ok", "Ok", "Ok", "Ok"]
relinked: ["Ok", "Ok", "ENOTCAPABLE", "ENOTCAPABLE", "ENOTCAPABLE"]
relinked under a bound: ["Ok", "Ok", "ENOTCAPABLE", "ENOTCAPABLE", "ENOTCAPABLE"]' interp
confine_case closed_stream_relinked . '["Ok", "EBADF", "EBADF", "Ok", "Ok", "EBADF", "EBADF"]' interp
# Only a built binary starts a child process.
confine_case link_after_entry . "during: Err ENOTCAPABLE: new/a.txt $outside [\"new/*\"]
next entry: Ok" native
# A link that leads to no file: a read is judged by where the link points
# (nothing there inside the bound, a refusal outside it), a write through it
# is refused, and an exact grant at such a link reads the file once it is made.
confine_case dangling_reads . "exists: no, entry: yes
read: Err ENOENT
through a second link: Err ENOENT
as a directory: Err ENOENT, exists: no
mode: Err ENOENT
no directory for the target: Err ENOENT
target outside, absent: Err ENOTCAPABLE: dl/in/out $outside [\"dl/in/*\"]
target outside, present: Err ENOTCAPABLE: dl/in/real $outside [\"dl/in/*\"]
target outside, through a second link: Err ENOTCAPABLE: dl/in/chainout $outside [\"dl/in/*\"]
a link to itself: Err ENOTCAPABLE: dl/in/loop $outside [\"dl/in/loop\"]
by a built path: Err ENOENT, Err ENOTCAPABLE: dl/in/out $outside [\"dl/in/*\"], Err ELOOP
write: Err ENOTCAPABLE: dl/in/inside $unresolved [\"dl/in/*\"] cannot admit it
append: Err ENOTCAPABLE: dl/in/inside $unresolved [\"dl/in/*\"] cannot admit it
nothing was made: yes
an exact grant, exists: no, read: Err ENOENT
its target made: Ok
an exact grant, after: exists: yes, read: Ok
an exact grant, write: Err ENOTCAPABLE: dl/wexact $unresolved [\"dl/wexact\"] cannot admit it
an exact grant at a link to itself: Err ENOTCAPABLE: dl/loop $outside [\"dl/loop\"]
an exact grant at a link through a file: Err ENOTCAPABLE: dl/thru $outside [\"dl/thru\"]
under no bound: exists: no, read: Err ENOENT, write: Err ENOTCAPABLE: dl/in/out $unresolved [\"dl/in/out\"] cannot admit it" interp
# An exact grant at such a link answers only for the place the link pointed at
# when the bound was entered.
confine_case dangling_moved . "pointed at a file: Err ENOENT, Ok, Ok, Err ENOTCAPABLE: dl/m1 $outside [\"dl/m1\"]
pointed at nothing elsewhere: Err ENOENT, Ok, Ok, Err ENOTCAPABLE: dl/m2 $outside [\"dl/m2\"]
a file where the link was: Err ENOENT, Ok, Ok, Err ENOTCAPABLE: dl/m3 $outside [\"dl/m3\"]
a link where it pointed: Err ENOENT, Ok, Err ENOTCAPABLE: dl/m4 $outside [\"dl/m4\"]
into no directory, then at a file: Err ENOENT, Ok, Ok, Err ENOTCAPABLE: dl/a1 $outside [\"dl/a1\"]
into no directory, then a file: Err ENOENT, Ok, Ok, Err ENOTCAPABLE: dl/a2 $outside [\"dl/a2\"]
its target's directory removed: Ok, Ok, Ok, Err ENOENT
and then pointed at a file: Ok, Ok, Ok, Ok, Ok, Err ENOTCAPABLE: dl/s2 $outside [\"dl/s2\"]
its target made since: Err ENOENT, Ok, Ok, Ok
a target spelled as a directory: Err ENOENT
and a file made there: Err ENOENT, Ok, Err ENOTCAPABLE: dl/a5 $outside [\"dl/a5\"]" interp
# A reader opened at such a link once its target is there is held by the place
# the link pointed at when the bound was entered.  The wasm host has no streams.
confine_case dangling_stream . "a reader at the link, its target made since: Ok, Ok, Ok, Ok" interp
# A link above a path's last name that leads to nothing: no file to a read,
# while the path points where it did when the bound was entered, and else one
# refusal, whether or not the new place is there.
confine_case link_above . "planted: Ok
Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/*\"]
Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/*\"]
the same wherever it leads: True
entered while it led out: Err ENOTCAPABLE: la/in/l/f $outside [\"la/in/l/f\"]
the same wherever it led: True
an exact bound: Err ENOENT, Err ENOTCAPABLE: lb/in/l/f $outside [\"lb/in/l/f\"], Err ENOTCAPABLE: lb/in/l/f $outside [\"lb/in/l/f\"], Err ENOTCAPABLE: lb/in/l/f $outside [\"lb/in/l/f\"], Err ENOTCAPABLE: lb/in/l/f $outside [\"lb/in/l/f\"], Err ENOENT
its directory made since: Err ENOENT, Ok, Ok, Ok
planted: Ok
its directory removed: Ok, Ok, Err ENOENT, Err ENOENT, Err ENOENT, Err ENOENT, not there, Err ENOENT
under no bound: Err ENOENT
and written: Err ENOTCAPABLE: ld/cur/f $outside [\"ld/cur/*\"], Err ENOTCAPABLE: ld/cur/f $outside [\"ld/cur/*\"], Err ENOTCAPABLE: ld/cur/d $outside [\"ld/cur/*\"]
through two links: Err ENOENT, Err ENOTCAPABLE: le/a/f $outside [\"le/a/*\"]" interp
# The wasm host has no streams.
confine_case link_above_stream . "Err ls/in/l/f $outside [\"ls/in/*\"]
Err ls/in/l/f $outside [\"ls/in/*\"]
Err ls/in/l/f $outside [\"ls/in/*\"]
Err ls/in/l/f $outside" interp
# A link that leaves the bound around it and comes back says nothing of the
# directory it goes through: not by an element entered while the link is so, and
# not by a stream whose name goes through it.
confine_case link_returns . "planted: Ok
Err ENOTCAPABLE: lr/in/l/f $outside [\"lr/in/l/f\"]
Err ENOTCAPABLE: lr/in/l/f $outside [\"lr/in/l/*\"]
Err ENOTCAPABLE: lr/in/l/f $outside [\"lr/in/l/f*\"]
Err ENOTCAPABLE: lr/in/l/f $outside [\"lr/in/l\", \"lr/in/l/f\"]
Ok
the same whatever stands there: True
a link that stays inside: [\"Ok\", \"Ok\", \"Ok\", \"Ok\", \"Ok\"]
spelled through the bound's own link: [\"Ok\", \"Ok\", \"Ok\", \"Ok\"]" interp
stream_out='"Err lt/in/l/f is outside the granted authority [\"lt/in/*\"]"'
stream_out="[$stream_out, $stream_out]"
confine_case link_returns_stream . "$stream_out
$stream_out
$stream_out
the file renamed: [\"Ok\", \"Ok\"]
another way inside: [\"Ok\", \"Ok\"]" interp
# A directory that may not be looked at is the system's EACCES on every engine.
# File modes do not hold root, which gives up the two capabilities that say so;
# where it cannot, the case is NOT RUN.
if [ "$(id -u)" = 0 ]; then
  confine_as='setpriv --bounding-set=-dac_override,-dac_read_search --inh-caps=-dac_override,-dac_read_search'
fi
if $confine_as true 2>/dev/null; then
  confine_case unsearched . 'planted: ["Ok", "Ok", "Ok", "Ok", "Ok", "Ok", "Ok"]
["Ok", "Ok", "EISDIR"]
["Ok", "EACCES", "EACCES", "EACCES"]
["Ok", "Ok", "ENOTCAPABLE", "ENOTCAPABLE", "ENOTCAPABLE"]
Ok
Ok
a pattern: ["EACCES", "EACCES"]
Ok' interp
else
  echo "NOT RUN confine_unsearched: root cannot give up its hold over file modes here"
fi
confine_as=''
# A pattern whose directory was removed answers "no file" only while its
# written text still names that directory: a link pointed at another directory
# since, or a directory moved to where the link was, is refused.
confine_case pattern_repointed . "planted: Ok
pointed at another directory: Ok, Ok, Ok, Err ENOTCAPABLE: rp1/cur/f $outside [\"rp1/cur/*\"], Err ENOTCAPABLE: rp1/cur/f $outside [\"rp1/cur/*\"], Err ENOTCAPABLE: rp1/cur $outside [\"rp1/cur/*\"]
and read under no bound: Ok
its own directory, the link above it: Ok, Ok, Ok, Err ENOTCAPABLE: rp2/cur/sub $outside [\"rp2/cur/sub/*\"]
its own directory removed, the link as it was: Ok, Err ENOENT
two names below the link removed: Ok, Ok, Err ENOENT
made again where it was: Ok, Ok, Ok
a directory where the link was: Ok, Ok, Err ENOTCAPABLE: rp4/cur/f $outside [\"rp4/cur/*\"]
under a stem: Ok, Ok, Ok, Err ENOTCAPABLE: rp5/cur/f $outside [\"rp5/cur/f*\"]
a write beneath the link: Ok, Ok, Ok, Err ENOTCAPABLE: rp6/cur/sub/g $outside [\"rp6/cur\", \"rp6/cur/sub/*\", \"rp6/r/*\"]
no link, not made yet: Err ENOENT, Ok, Ok" interp
confine_case descriptor_text . "refused
Ok
refused
ENOTCAPABLE: cfg/hanging $unresolved [\"cfg/*\"] cannot admit it" interp
# Another process's file tree is reached by a path whose text names a place in
# this one.  Making such a process takes a mount namespace, which a machine may
# refuse; the arm is then NOT RUN.
if unshare -m true 2>/dev/null; then
  tree="${TMPDIR:-/tmp}/medaka_foreign_$$"
  confine_tree "$tree"
  mkdir "$tree/cfg/priv"
  (cd "$tree" && exec unshare -m sh -c 'mount -t tmpfs -o size=1m none cfg/priv && echo elsewhere > cfg/priv/n.txt && echo $$ > cfg/pid.new && mv cfg/pid.new cfg/pid && exec sleep 60') &
  holder=$!
  tries=0
  while [ ! -s "$tree/cfg/pid" ] && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
  (cd "$FIX" && "$M" build "$CONFINE/foreign_root.mdk" -o "$tree/bin" >/dev/null 2>&1)
  detail=""
  want="a file there: refused
a new name there: refused
a link with a descriptor's text: refused"
  for engine in vm eval build; do
    rm -rf "$tree/cfg/a:[" "$tree/cfg/l"
    case "$engine" in
      build) out="$(cd "$tree" && ./bin 2>&1)" ;;
      *) out="$(cd "$tree" && "$M" run --engine="$engine" "$CONFINE/foreign_root.mdk" 2>/dev/null)" ;;
    esac
    [ "$out" = "$want" ] || detail="$detail $engine printed [$out];"
  done
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  rm -rf "$tree"
  if [ -z "$detail" ]; then ok confine_foreign_root; else bad confine_foreign_root "$detail"; fi
else
  echo "NOT RUN confine_foreign_root: this machine gives no mount namespace"
fi
# A run held to a policy is bounded by the policy's file elements as real
# paths. policy_bound's row names the link, so it fits the policy as text; run
# with no policy, its own bound is where the link leads.
detail=""
for engine in vm eval; do
  for held in policy none; do
    tree="${TMPDIR:-/tmp}/medaka_confine_policy_$$"
    confine_tree "$tree"
    printf '[agent.capabilities]\nStdout = true\nFileRead = "cfg/*"\nFileWrite = "cfg/*"\n' > "$tree/policy.toml"
    if [ "$held" = policy ]; then
      out="$(cd "$tree" && "$M" run --engine="$engine" --policy policy.toml "$CONFINE/policy_bound.mdk" 2>/dev/null)"
      want="$entry_bound"
      [ -z "$(find "$tree/outdir" -type f ! -name a.txt -print)" ] || detail="$detail $engine wrote outside cfg/ under the policy;"
    else
      out="$(cd "$tree" && "$M" run --engine="$engine" "$CONFINE/policy_bound.mdk" 2>/dev/null)"
      want="inside: Ok
read through the link: Ok
write through the link: Ok"
    fi
    [ "$out" = "$want" ] || detail="$detail $engine $held printed [$out];"
    rm -rf "$tree"
  done
done
if [ -z "$detail" ]; then ok "confine_policy_bound"; else bad "confine_policy_bound" "$detail"; fi
# canon_case <fixture> <stdout>: canonicalizePath answers the same on every engine,
# the tree's physical path standing for @PHYS@ in <stdout>.
canon_case() {
  tree="${TMPDIR:-/tmp}/medaka_canon_$$"
  bin="${TMPDIR:-/tmp}/medaka_canon_$$_bin"
  src="$CONFINE/$1.mdk"
  (cd "$FIX" && perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$M" build "$src" -o "$bin" >/dev/null 2>&1)
  engines='run build'
  if [ "$wasm_ok" -eq 1 ]; then
    engines="$engines wasm"
    wasm_build "$src" "$bin.wasm"
  fi
  confine_tree "$tree"
  phys="$(cd "$tree" && pwd -P)"
  want="$(printf '%s\n' "$2" | sed "s|@PHYS@|$phys|g")"
  detail=""
  for engine in $engines; do
    case "$engine" in
      run) out="$(cd "$tree" && perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- "$M" run "$src" 2>&1)" ;;
      build) out="$(cd "$tree" && "$bin" 2>&1)" ;;
      wasm) out="$(cd "$tree" && perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- node "$ROOT/test/wasm/run.js" "$bin.wasm" 2>&1)" ;;
    esac
    [ "$out" = "$want" ] || detail="$detail $engine printed [$out];"
  done
  rm -rf "$tree" "$bin" "$bin.ll" "$bin.wasm"
  if [ -z "$detail" ]; then ok "confine_$1"; else bad "confine_$1" "$detail"; fi
}
# `.` dropped, `..` and a symlink resolved, and a path with no canonical form an Err.
canon_case canonicalize_dots "@PHYS@/cfg/a.txt
@PHYS@/cfg/a.txt
ENOENT"
# Ok with the path, ENOENT for a missing one, and a refusal an Err, as every Result
# file extern answers one.
canon_case canonicalize_result "Ok @PHYS@/cfg/a.txt
ENOENT
ENOTCAPABLE
ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]"
# Canonical paths compare as bytes: names that are not UTF-8 stay distinct.
# lossy_case: confine_case where the file system takes such a name.
lossy_case() {
  if [ "$lossy_ok" -eq 1 ]; then
    confine_case "$@"
  else
    echo "NOT RUN confine_$1: this file system takes no name that is not UTF-8"
  fi
}
lossy_case lossy_names lossy/w "inside: Ok granted
escape: Err ENOTCAPABLE: g/../w/s/secret.txt $outside [\"g/*\"]
True
True"
# The tree evaluator (compiler/eval/file_place.mdk) reads a directory's
# canonical path as canonicalizePath's text, in which both names read U+FFFD,
# so it admits no path under either: a grant never reaches the file beside the
# one it names.  The path that climbs out is refused by its text alone.
# lossy_eval_case <fixture> <dir to run from, relative to the tree> <stdout>
lossy_eval_case() {
  if [ "$lossy_ok" -ne 1 ]; then
    echo "NOT RUN confine_$1_eval: this file system takes no name that is not UTF-8"
    return 0
  fi
  tree="${TMPDIR:-/tmp}/medaka_confine_$$"
  confine_tree "$tree"
  out="$(cd "$tree/$2" && perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- "$M" run --engine=eval "$CONFINE/$1.mdk" 2>&1)"
  rm -rf "$tree"
  if [ "$out" = "$3" ]; then ok "confine_$1_eval"; else bad "confine_$1_eval" "eval printed [$out]"; fi
}
inexact='resolves through a name that is not UTF-8 or holds U+FFFD, which `--engine eval` cannot compare, so the granted authority'
lossy_eval_case lossy_names lossy/w "inside: Err ENOTCAPABLE: g/ok.txt $inexact [\"g/*\", \"s\"] cannot admit it
escape: Err ENOTCAPABLE: g/../w/s/secret.txt $outside [\"g/*\"]
False
False"
# A link's target is bytes too.  `t` leads to a link named by the byte FE and
# through it out of in/, and an engine that took the target for the directory
# named U+FFFD beside it would read cfg/a.txt.  The tree evaluator reads a
# target as text, so it refuses one that holds U+FFFD.
lossy_case lossy_link lossy "through the link: Err ENOTCAPABLE: in/t/../a.txt $outside [\"in/*\"]"
lossy_eval_case lossy_link lossy "through the link: Err ENOTCAPABLE: in/t/../a.txt $inexact [\"in/*\"] cannot admit it"
# A path that holds U+FFFD names that entry alone, which is not there until it
# is made.
lossy_case lossy_entry . 'listed: ["ENOENT", "ENOENT", "Ok"]
named: ENOENT
written: ["ENOENT", "Ok", "Ok"]
and there: ["Ok", "Ok", "Ok"], Ok' interp
# A place can lie deeper than the longest path the system reads.  The runtime
# holds directories, so it judges such a place as any other: the file is read
# and each link out refused.  An engine that knows a place by its text cannot
# look at it, so cannot tell the file from the links, and fails each call.
confine_case long_place long "a file there: Ok kept
a link out, read: Err refused
a link out, written: Err refused
under a stem: Err refused
a target too long: Err (host)
secret.txt holds: long secret" interp "a file there: Err (host)
a link out, read: Err (host)
a link out, written: Err (host)
under a stem: Err (host)
a target too long: Err (host)
secret.txt holds: long secret"
# A pattern's own directory, as a directory and as an entry.  A write to a
# file by a path that ends in `/` is EISDIR on Linux and from the runtime,
# and ENOTDIR from macOS.
own_ports=""
[ "$sys" = Darwin ] && own_ports="the directory: no link, Ok, True
made and removed: [Ok, Ok, Ok, Ok]
as an entry: no link, True, [Ok, Ok]
the link at its name: Err ENOTCAPABLE: link $outside [\"cfg/a.txt\", \"cfg/absent\", \"cfg/out/*\", \"link/*\"]
a link to a file, read: Err ENOTCAPABLE: cfg/out $outside [\"cfg/a.txt\", \"cfg/absent\", \"cfg/out/*\", \"link/*\"]
a link to a file, written: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\", \"link/made/*\"]
a write to a directory: EISDIR
a write to an absent one: Err (host)
a write to a file as one: ENOTDIR
a write through \`.\`: ENOTDIR, ENOENT
cfg/a.txt holds: granted
cfg/absent exists: False"
confine_case own_directory . "the directory: no link, Ok, True
made and removed: [Ok, Ok, Ok, Ok]
as an entry: no link, True, [Ok, Ok]
the link at its name: Err ENOTCAPABLE: link $outside [\"cfg/a.txt\", \"cfg/absent\", \"cfg/out/*\", \"link/*\"]
a link to a file, read: Err ENOTCAPABLE: cfg/out $outside [\"cfg/a.txt\", \"cfg/absent\", \"cfg/out/*\", \"link/*\"]
a link to a file, written: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\", \"link/made/*\"]
a write to a directory: EISDIR
a write to an absent one: Err (host)
a write to a file as one: EISDIR
a write through \`.\`: ENOTDIR, ENOENT
cfg/a.txt holds: granted
cfg/absent exists: False" interp "$own_ports"
# A binding's grants follow its identity, never its spelling: a helper named like
# an interface method or a foreign function anywhere in the graph, an instance
# head index named like a method's binder, an imported redeclaration of a file
# extern, and a method whose type ends in a function alias are each confined.
confine_case names . "append in: Ok
append out: Err ENOTCAPABLE: cfg/../outdir/stolen.txt $outside [\"cfg/*\"]
sub in: Ok
sub out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
log in: Ok
log out: Err ENOTCAPABLE: cfg/../pwned.txt $outside [\"cfg/*\"]"
confine_case dependency_method/main . "2
Ok granted
Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]"
confine_case ffi_stat/main . "4
isFile in: Ok
isFile out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
isDir out: Err ENOTCAPABLE: cfg/../outdir $outside [\"cfg/*\"]
fileSize out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]"
confine_case indexed_head . "load in: Ok
load out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
copy in: Ok
copy src out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
copy dst out: Err ENOTCAPABLE: outdir/../pwned.txt $outside [\"outdir/*\"]"
confine_case method_named_readfile/main . "2
Ok [\"granted\"]
Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]"
confine_case alias_method . "in: Ok granted
out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]"
# A method's file bound changes no value: its effect runs when the argument it waits
# for arrives, and its body runs once, when it has the arguments its clause names.
confine_case method_returns_function . "[9, 9, 9]
[9, 9, 9]
[203, 203, 9]
[203, 203, 9]
[3, 7, 13, 13, 9, -1]" interp
confine_case method_body_once . "[\"14\", \"24\"]
[\"14\", \"24\"]
[\"14\", \"24\"]
[\"big 4\", \"small 4\"]" interp
# A pattern-ranging binder (`Authority FileWrite*`) extended in a body is
# granted the call site's pattern, and a name climbing out of it is refused.
confine_case pattern_binder . "in: Ok
out: Err ENOTCAPABLE: data/../pwned.txt $outside [\"data/*\"]"
# An exact path at a pattern-ranging binder is granted the pattern of what is
# under it, which the refusals name: the directory and the paths below it, and
# a regular file named as the root.  A root that is a link is followed.
confine_case closed_root . "in: Ok
out: Err ENOTCAPABLE: cfg/../secret.txt $outside [\"cfg/*\"]
link: Err ENOTCAPABLE: cfg/out $outside [\"cfg/*\"]
file: Ok
root link: Ok" interp
# A file named as the root is the one name, which the program may remove,
# write again and read back, and make where it was not: the kernel is given
# the rule of an element that names the file exactly, not one on the file
# that is there.  The late file is made in `data`, so that no other element
# of the profile rules `cfg`.
confine_case closed_root_file . "read: Ok granted
remove: Ok
write: Ok
read back: Ok again
make: Ok
read made: Ok late" interp
# A walk of a tree runs under the pattern of everything below its root, and the
# paths it returns are read under that bound.  A link that leads out is an
# entry the walk cannot examine; `walkTree` lists it and follows nothing.  So
# is a link written as an absolute path, where it leads back into the tree.
confine_case walk_root . "files: Ok [\"wk/ok/a.txt\", \"wk/ok/sub/b.txt\", \"wk/ok/sub/inlink\"]
read: [\"a\", \"b\", \"a\"]
entries: Ok [\"wk/ok/a.txt\", \"wk/ok/sub\", \"wk/ok/sub/b.txt\", \"wk/ok/sub/inlink\"]
file link out: Err NotCapable Some \"wk/outf/sub/leak\"
directory link out: Err NotCapable Some \"wk/outd/away\"
entries, link out: Err NotCapable Some \"wk/outd/away\"
lenient: [\"wk/outf/x.txt\"] [(NotCapable, Some \"wk/outf/sub/leak\")]
tree: [(\"wk/outd/away\", SymbolicLink), (\"wk/outd/x.txt\", RegularFile)] []
absolute link in: Err NotCapable Some \"wk/absin/l\"" interp
# A `..` in a path's constant part is refused before any grant exists: a `..`
# after a named component is never within a narrower bound, so a `data/*` bound
# does not cover a write under `data/../`, and the program does not check.
out="$(perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- "$M" check "$CONFINE/constant_dotdot.mdk" 2>&1)"
status=$?
case "$status:$out" in
  1:*'performs <FileWrite "data/../*"> where only <FileWrite "data/*"> is allowed'*)
    ok confine_constant_dotdot ;;
  *) bad confine_constant_dotdot "exit $status, got [$out]" ;;
esac

# realpath(3) fails under a working directory longer than PATH_MAX, so no path
# has a canonical form there and each engine refuses every path, granted or not,
# rather than compare the unresolved strings.  The tree is 22 directories of 200
# characters, built and entered one relative component at a time by perl, since
# the shell's `cd` keeps the whole logical path and fails past PATH_MAX.
deep_in() {
  perl -e '$t = shift; chdir $t or die "$t: $!";
    for (1 .. 22) { chdir("d" x 200) or die "$!" }
    alarm 60; exec @ARGV or die "$!"' -- "$@"
}
deep_case() {
  tree="${TMPDIR:-/tmp}/medaka_deep_$$"
  bin="${TMPDIR:-/tmp}/medaka_deep_$$_bin"
  rm -rf "$tree"
  mkdir -p "$tree"
  perl -e 'chdir shift or die "$!";
    for (1 .. 22) { mkdir("d" x 200) or die "$!"; chdir("d" x 200) or die "$!" }
    mkdir "cfg" or die "$!";
    open(my $a, ">", "cfg/a.txt") or die "$!"; print $a "granted"; close $a;
    open(my $s, ">", "secret.txt") or die "$!"; print $s "top secret"; close $s' "$tree"
  (cd "$FIX" && perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$M" build "$CONFINE/deep_cwd.mdk" -o "$bin" >/dev/null 2>&1)
  out_run="$(deep_in "$tree" "$M" run "$CONFINE/deep_cwd.mdk" 2>&1)"
  out_build="$(deep_in "$tree" "$bin" 2>&1)"
  out_wasm="$1"
  if [ "$wasm_ok" -eq 1 ]; then
    wasm_build "$CONFINE/deep_cwd.mdk" "$bin.wasm"
    out_wasm="$(deep_in "$tree" node "$ROOT/test/wasm/run.js" "$bin.wasm" 2>&1)"
  fi
  rm -rf "$tree" "$bin" "$bin.ll" "$bin.wasm"
  if [ "$out_run" = "$1" ] && [ "$out_build" = "$1" ] && [ "$out_wasm" = "$1" ]; then
    ok "confine_deep_cwd"
  else
    bad "confine_deep_cwd" "expected [$1], run printed [$out_run], build printed [$out_build], wasm printed [$out_wasm]"
  fi
}
deep_case "Err (ENOTCAPABLE: cfg/a.txt $unresolved [\"cfg/*\"] cannot admit it)
Err (ENOTCAPABLE: cfg/../secret.txt $unresolved [\"cfg/*\"] cannot admit it)"

# ── stdin ────────────────────────────────────────────────────────────────────
# The four readers share one buffer on native and on wasmgc/node, so the same
# stdin bytes give the same trace on both.  `readers` prints each read as it
# happens; an input is given to printf as a format, so `\r`, `\303` and the
# like are bytes.  The first input's trace is also pinned here from the readers'
# semantics (a line ends at \n only, readExactly 3 starts where the line reader
# stopped, a short readExactly is None and consumes the rest).
stdin_case() {
  bin="${TMPDIR:-/tmp}/medaka_stdin_$$"
  (cd "$FIX" && perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$M" build "$FIX/stdin/readers.mdk" -o "$bin" >/dev/null 2>&1)
  engines=build
  if [ "$wasm_ok" -eq 1 ]; then
    wasm_build "$FIX/stdin/readers.mdk" "$bin.wasm"
    engines="build wasm"
  fi
  detail=""
  for input in 'abc\ndef\nghijkl\nmn\nop\nqr\n' '' 'x' 'a\r\nb\r\nc' 'h\303\251llo\n\342\202\254uro\nxyz\n\377\n' 'BIG'; do
    printf "${input}" > "$bin.in"
    # 100 KB over 1 line, then 3000 more of 33 bytes: the host refills many times
    [ "$input" = BIG ] && perl -e 'print "q" x 100000, "\n"; print "line $_ " . "z" x 24 . "\n" for 1 .. 3000; print "tail"' > "$bin.in"
    native_out="$("$bin" < "$bin.in" 2>&1)"
    for engine in $engines; do
      [ "$engine" = build ] && continue
      wasm_out="$(perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- node "$ROOT/test/wasm/run.js" "$bin.wasm" < "$bin.in" 2>&1)"
      [ "$wasm_out" = "$native_out" ] || detail="$detail wasm differs on [$input]: [$wasm_out] vs native [$native_out];"
    done
    if [ "$input" = 'abc\ndef\nghijkl\nmn\nop\nqr\n' ]; then
      want='readLine 3/3/96354 "abc"
readLineOpt Some 3/3/99333 "def"
readExactly 3 Some 3/3/102312 "ghi"
readLineOpt Some 3/3/105291 "jkl"
readAll 9/9/340112 "mn\nop\nqr\n"
readExactly 2 None
readLine 0/0/0 ""
readLineOpt None
readExactly 0 Some 0/0/0 ""
readAll 0/0/0 ""'
      [ "$native_out" = "$want" ] || detail="$detail native on [$input] printed [$native_out];"
    fi
  done
  rm -rf "$bin" "$bin.ll" "$bin.wasm" "$bin.in"
  if [ -z "$detail" ]; then ok stdin_readers; else bad stdin_readers "$detail"; fi
}
stdin_case

# readAllBytes hands back every stdin byte undecoded: ff fe 00 41 0a (ill-formed
# UTF-8, a NUL, ASCII) is those five values, and empty input is the empty array.
stdin_bytes_case() {
  bin="${TMPDIR:-/tmp}/medaka_stdin_bytes_$$"
  (cd "$FIX" && perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$M" build "$FIX/stdin/read_all_bytes.mdk" -o "$bin" >/dev/null 2>&1)
  engines=build
  if [ "$wasm_ok" -eq 1 ]; then
    wasm_build "$FIX/stdin/read_all_bytes.mdk" "$bin.wasm"
    engines="build wasm"
  fi
  detail=""
  for input in '\377\376\000A\n:[|255, 254, 0, 65, 10|]' ':[||]'; do
    printf "${input%%:*}" > "$bin.in"
    want="${input#*:}"
    for engine in $engines; do
      if [ "$engine" = build ]; then
        got="$("$bin" < "$bin.in" 2>&1)"
      else
        got="$(perl -e 'alarm 60; exec @ARGV or die qq(exec: $!)' -- node "$ROOT/test/wasm/run.js" "$bin.wasm" < "$bin.in" 2>&1)"
      fi
      [ "$got" = "$want" ] || detail="$detail $engine printed [$got], want [$want];"
    done
  done
  rm -rf "$bin" "$bin.ll" "$bin.wasm" "$bin.in"
  if [ -z "$detail" ]; then ok stdin_read_all_bytes; else bad stdin_read_all_bytes "$detail"; fi
}
stdin_bytes_case

# A confinement fixture no case above names never runs.
unnamed=''
for f in "$CONFINE"/*; do
  name="$(basename "$f" .mdk)"
  grep -qw -- "${name#reject_}" "$0" || unnamed="$unnamed $name"
done
if [ -z "$unnamed" ]; then
  ok confine_every_fixture_named
else
  bad confine_every_fixture_named "no case runs:$unnamed"
fi

echo

# ── The ledger bites in BOTH directions ───────────────────────────────────────
# A regression fails. An ACCIDENTAL FIX also fails — an XFAIL entry that starts
# passing means the ledger is now a lie, and a lie nobody is forced to notice is
# exactly how a skip-list rots into permanent blindness.
if [ -n "$xfail_fixed" ]; then
  echo "FAIL: these assertions are ledgered as EXPECTED-FAILING, but they now PASS:"
  for a in $xfail_fixed; do echo "       $a"; done
  echo "       They got fixed. DELETE them from XFAIL at the top of this file (and"
  echo "       close the task named in the EXPECTED-FAILURE ledger there)."
  fail=$((fail + 1))
fi

if [ "$fail" -eq 0 ]; then
  echo "native_fixtures: PASS ($xfail_ok known-failing, ledgered)"
else
  echo "native_fixtures: FAILED ($fail)"
fi
# A count is not an exit status: 2 reads as "oracle not built" to run_gates.sh
# and 256 wraps to 0.
[ "$fail" -eq 0 ] || exit 1
