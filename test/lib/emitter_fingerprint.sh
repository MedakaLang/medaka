# test/lib/emitter_fingerprint.sh — the fingerprint of the sources ./medaka_emitter
# is built from (FP_FULL), sourceable.
#
# Two consumers, which must compute the same value:
#   * test/build_native_medaka.sh, which bakes it into the emitter at stage A;
#   * compiler/driver/emitter_stamp.mdk, which recomputes it over the live tree and
#     compares it with what a running emitter says.
# Sourcing defines names and prints nothing. The functions read $ROOT.

# The entry and search roots stage A hands the emitter, spelled repo-relative for
# test/emitter_source_set.awk. The two must name the same graph: the fingerprint's
# whole claim is that it covers everything stage A actually compiles.
FP_ENTRY="compiler/entries/llvm_emit_modules_main.mdk"
FP_ROOTS="compiler:stdlib"

# sha256 where available (Linux coreutils / macOS `shasum`); `cksum` is the POSIX
# floor. The digest is both the staleness fingerprint and the build-cache key and
# entry checksum, so a 32-bit CRC collision on the cache path would serve a wrong
# binary. The cksum floor is therefore cache-ineligible (the build script empties
# CACHE_DIR), and emitter_stamp.mdk takes it for no answer; the rebuild checks still
# use it, where a weak hash only risks a missed rebuild, which
# FORCE_EMITTER_REBUILD=1 always overrides.
# HASH_KIND is decided once here; hash_stream and the cache gate both read it.
if command -v sha256sum >/dev/null 2>&1; then HASH_KIND=sha256sum
elif command -v shasum >/dev/null 2>&1; then HASH_KIND=shasum
else HASH_KIND=cksum
fi
hash_stream() {
  case "$HASH_KIND" in
    sha256sum) sha256sum ;;
    shasum) shasum -a 256 ;;
    *) cksum ;;
  esac
}

# The FP_FULL file set, one repo-relative path per line, LC_ALL=C sorted.
# Run with $ROOT as cwd.
#
# The walker is skipped outright (not just on failure) when compiler/medaka.toml
# grows a `[dependencies]` section: it models a search of the source roots only, so a declared
# cross-project dep would resolve to a root it never searches and it would
# UNDER-report the closure — the one direction that is unsafe.
fp_full_file_list() {
  _closure=""
  if ! grep -q '^[[:space:]]*\[dependencies\]' compiler/medaka.toml 2>/dev/null; then
    _closure="$(awk -v entry="$FP_ENTRY" -v roots="$FP_ROOTS" -f test/emitter_source_set.awk /dev/null)" || _closure=""
  fi
  if [ -z "$_closure" ]; then
    echo "note: emitter import-closure walk unavailable — hashing all of compiler/ for FP_FULL." >&2
    _closure="$(find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print)"
  fi
  { printf '%s\n' "$_closure"
    find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print
    find -H runtime \( -path runtime/bdwgc/prefix -o -path 'runtime/bdwgc/.prefix.*' \) -prune -o \( -name '*.c' -o -name '*.h' -o \( -path 'runtime/bdwgc/*' -type f \) \) -print
  } | LC_ALL=C sort -u
}

src_fingerprint_full() {
  ( cd "$ROOT" && fp_full_file_list | while IFS= read -r f; do
      printf '%s\n' "$f"
      cat "$f"
    done ) | hash_stream | cut -d' ' -f1
}
