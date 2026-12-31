#!/bin/sh
# shell-because: the derivation reads shell text (pds/test/constant_time_*.sh)
# and JSON (docs/findings/*/summary.json); the native toolchain has no parser
# for the first and the second is three keys of awk away from done here.
#
# `compiler/support/pinned_paths.mdk` reads the list this script writes: one repo-relative
# path per line is a format both depend on.
#
# ONE derived list of byte-pinned paths: test/pinned_paths.txt (sorted, one
# repo-relative path per line). A path is on the list when it is tracked and
#   (i)  it is a key of a "source_pins" object in any docs/findings/*/summary.json, or
#   (ii) it appears on a non-comment line of any pds/test/constant_time_*.sh,
#        after a leading $ROOT/, ${ROOT}/ or $tree/ is stripped, or
#   (iii) it is a `file` of a test/lint_path_exempt.toml row whose reason says
#        "emitted closure pinned by": the script pins those through the IR it
#        emits (stdlib/bytes.mdk, stdlib/mut_bytes.mdk), naming them on no line.
#   (iv) it is a tracked .mdk file in the transitive import closure of an entry
#        program (pds/test/constant_time_*_main.mdk, named on a non-comment line
#        of a constant_time_*.sh). `import a.b` resolves against stdlib/, pds/,
#        pds/lib/ and the importing file's directory (a/b.mdk). This catches
#        files the scripts pin only through the IR they emit (stdlib/array.mdk,
#        stdlib/u8.mdk), which rule (iii) reaches only when an exempt row exists.
# Rule (iii) matches the phrase "emitted closure pinned by", which assertion 0 of
# test/diff_compiler_lint_baseline.sh also matches: reword it in one place and
# the list silently shortens.
# Limit: a "source_pins" object must have one key per line; a one-line object is
# refused (exit 1) rather than read as empty.
# The rule over-approximates on purpose: a list that is too long only adds
# census rows; one that is too short is the bug. constant_time_parity.sh pins
# values, not bytes, and names only its probe main; the library files that
# probe imports are already named by the other three scripts, so rule (ii)
# is covered by rule (iv) through its entry.
#
# Usage:
#   sh test/pinned_paths.sh              CHECK: regenerate, diff against test/pinned_paths.txt
#   sh test/pinned_paths.sh --write      REGENERATE test/pinned_paths.txt
#   sh test/pinned_paths.sh --gen        print the derived list
#   sh test/pinned_paths.sh --census RULE [EXEMPT_TOML]
#       RUN THIS BEFORE a drain of RULE rewrites anything. Lists every raw
#       finding of RULE (an empty --exempt and --baseline) on a listed .mdk path that has no row for
#       RULE in the exempt table (default test/lint_path_exempt.toml). Each
#       output line is "RULE<TAB>FILE". Exit 1 if there is any.
# Env overrides (for mutation tests): PINNED_SUMMARIES, PINNED_SCRIPTS
# (space-separated file lists), PINNED_EXEMPT (rule iii), MEDAKA.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MEDAKA="${MEDAKA:-$ROOT/medaka}"
LIST_REL="test/pinned_paths.txt"

cd "$ROOT" || exit 2

# import_closure ENTRY...: print every .mdk file reached from the entries.
import_closure() {
  seen="$(mktemp)"; todo="$(mktemp)"
  printf '%s\n' "$@" >"$todo"
  while [ -s "$todo" ]; do
    f="$(head -n 1 "$todo")"
    sed '1d' "$todo" >"$todo.n"; mv "$todo.n" "$todo"
    grep -Fxq "$f" "$seen" && continue
    [ -f "$f" ] || continue
    printf '%s\n' "$f" >>"$seen"
    dir="$(dirname "$f")"
    sed -n 's/^import[[:space:]]\{1,\}\([A-Za-z0-9_.]*\).*/\1/p' "$f" | sed 's/\.$//' \
      | while IFS= read -r m; do
          rel="$(printf '%s' "$m" | tr . /).mdk"
          for base in stdlib pds pds/lib "$dir"; do
            [ -f "$base/$rel" ] && printf '%s\n' "$base/$rel"
          done
        done >>"$todo"
  done
  cat "$seen"
  rm -f "$seen" "$todo"
}

gen() {
  summaries="${PINNED_SUMMARIES:-$(ls docs/findings/*/summary.json 2>/dev/null)}"
  scripts="${PINNED_SCRIPTS:-$(ls pds/test/constant_time_*.sh 2>/dev/null)}"
  for s in $summaries; do
    if grep -qE '"source_pins"[[:space:]]*:[[:space:]]*\{[^}]*"[^"]+"[[:space:]]*:' "$s"; then
      echo "FAIL: $s has a one-line \"source_pins\" object; put one key per line" >&2
      exit 1
    fi
  done
  entries="$(for s in $scripts; do
      grep -v '^[[:space:]]*#' "$s" | sed 's#\${ROOT}/##g; s#\$ROOT/##g; s#\$tree/##g' | grep -oE 'pds/test/constant_time_[A-Za-z0-9_]*_main\.mdk'
    done | LC_ALL=C sort -u)"
  tracked="$(mktemp)"
  git ls-files >"$tracked"
  {
    for s in $summaries; do
      awk '
        /"source_pins"[[:space:]]*:[[:space:]]*\{/ { inpins = 1; next }
        inpins && /\}/ { inpins = 0 }
        inpins && /^[[:space:]]*"[^"]+"[[:space:]]*:/ {
          k = $0; sub(/^[[:space:]]*"/, "", k); sub(/".*$/, "", k); print k
        }' "$s"
    done
    awk '
      /^\[\[entry\]\]/ { file = ""; next }
      /^file = "/ { v = $0; sub(/^file = "/, "", v); sub(/"$/, "", v); file = v }
      /^reason = ".*emitted closure pinned by/ { print file }' "${PINNED_EXEMPT:-test/lint_path_exempt.toml}"
    for s in $scripts; do
      grep -v '^[[:space:]]*#' "$s" \
        | sed 's#\${ROOT}/##g; s#\$ROOT/##g; s#\$tree/##g' \
        | grep -oE '[A-Za-z0-9_./-]+'
    done
    # shellcheck disable=SC2086
    [ -z "$entries" ] || import_closure $entries
  } | grep -Fxf "$tracked" | LC_ALL=C sort -u
  rm -f "$tracked"
}

case "${1:-}" in
  --gen)
    gen
    ;;
  --write)
    gen >"$ROOT/$LIST_REL" || exit 1
    echo "-- regenerated $LIST_REL ($(wc -l <"$ROOT/$LIST_REL") paths)"
    ;;
  --census)
    rule="${2:-}"
    [ -n "$rule" ] || { echo "usage: sh test/pinned_paths.sh --census RULE [EXEMPT_TOML]"; exit 2; }
    exempt="${3:-$ROOT/test/lint_path_exempt.toml}"
    scratch="$(mktemp -d)"
    trap 'rm -rf "$scratch"' EXIT INT TERM
    MEDAKA_LINT_CACHE_DIR="$scratch/cache"
    export MEDAKA_LINT_CACHE_DIR
    "$MEDAKA" lint --list-rules --names 2>/dev/null | grep -qFx "$rule" \
      || { echo "census: unknown rule $rule"; exit 2; }
    targets=""
    for p in $(grep '\.mdk$' "$ROOT/$LIST_REL"); do
      targets="$targets $ROOT/$p"
    done
    # shellcheck disable=SC2086
    "$MEDAKA" lint --internal --exempt=/dev/null --baseline=/dev/null --only="$rule" $targets >"$scratch/raw" 2>&1
    lint_status=$?
    if [ "$lint_status" -gt 1 ]; then
      echo "census: lint exited $lint_status; refusing to read its output as a census"
      sed 's/^/  /' "$scratch/raw" | head -n 5
      exit 2
    fi
    if [ "$lint_status" -eq 1 ] && ! grep -qE "^[a-z]+: [^ ]+:[0-9]+:[0-9]+: \[" "$scratch/raw"; then
      echo "census: lint exited 1 but printed no finding lines; refusing to read that as clean"
      sed 's/^/  /' "$scratch/raw" | head -n 5
      exit 2
    fi
    # finding lines: "<severity>: <abs path>:<line>:<col>: [<rule>] ..."
    grep -oE "^[a-z]+: [^ ]+:[0-9]+:[0-9]+: \[$rule\]" "$scratch/raw" \
      | sed -E "s#^[a-z]+: ##; s#:[0-9]+:[0-9]+: \[.*##; s#^$ROOT/##" | LC_ALL=C sort -u >"$scratch/files"
    # exempt rows as "file<TAB>rule" pairs
    awk '
      /^\[\[entry\]\]/ { file = ""; next }
      /^file = "/ { v = $0; sub(/^file = "/, "", v); sub(/"$/, "", v); file = v }
      /^rules = \[/ {
        r = $0; sub(/^rules = \[/, "", r); sub(/\].*$/, "", r); gsub(/[" ]/, "", r)
        n = split(r, a, ","); for (i = 1; i <= n; i++) print file "\t" a[i]
      }' "$exempt" >"$scratch/rows"
    missing=0
    tab="$(printf '\t')"
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if ! grep -qxF "$f$tab$rule" "$scratch/rows"; then
        printf '%s\t%s\n' "$rule" "$f"
        missing=1
      fi
    done <"$scratch/files"
    exit "$missing"
    ;;
  "")
    [ -f "$ROOT/$LIST_REL" ] || { echo "FAIL: missing $LIST_REL"; echo "  regenerate: sh test/pinned_paths.sh --write"; exit 1; }
    out="$(mktemp)"
    gen >"$out"
    if ! diff "$ROOT/$LIST_REL" "$out" >/dev/null; then
      echo "FAIL: $LIST_REL is out of date with the pin manifests"
      diff "$ROOT/$LIST_REL" "$out"
      echo "  regenerate: sh test/pinned_paths.sh --write"
      rm -f "$out"
      exit 1
    fi
    rm -f "$out"
    echo "ok: $LIST_REL matches the derived list"
    ;;
  *)
    echo "usage: sh test/pinned_paths.sh [--write|--gen|--census RULE [EXEMPT_TOML]]"
    exit 2
    ;;
esac
