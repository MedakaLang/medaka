# lib_must_fail.sh — sourced by test/diff_compiler_must_fail.sh and
# test/must_fail_census.sh, never run by itself.

# must_fail_corpus_is_empty <fixture-dir>
#
# Asked by a caller whose own loop over <fixture-dir>/*/ read no fixture. Exit 0, with
# a loud line, when the corpus really holds none; exit 1 when the loop missed one or the
# directory cannot be trusted. The second reading is `find` for claim files at any
# depth, which shares no glob with the callers, and it counts any subdirectory too, so
# a fixture that lost its claim.txt is not an empty corpus. The tracked README.md is
# what tells an empty corpus from a wrong or a wiped directory.
must_fail_corpus_is_empty() {
  if [ ! -f "$1/README.md" ]; then
    echo "FAIL: read no must-fail fixture, and $1/README.md is missing: this is not the corpus."
    return 1
  fi
  _mf_found="$(find "$1" -name claim.txt)" && _mf_dirs="$(find "$1" -type d)" || {
    echo "FAIL: read no must-fail fixture, and \`find\` could not read $1."
    return 1
  }
  if [ -n "$_mf_found" ] || [ "$_mf_dirs" != "$1" ]; then
    echo "FAIL: read no must-fail fixture, but $1 is not empty:"
    printf '%s\n' "$_mf_found" "$_mf_dirs" | grep -vxF "$1" | sed '/^$/d;s/^/       /'
    echo "  A suite that checked NOTHING must never report green."
    return 1
  fi
  echo "🈳 THE MUST-FAIL CORPUS IS EMPTY: no open bug is pinned, so NOTHING WAS GRADED."
  echo "   Two readings of $1 agree. This passes; the next bug pinned there is graded again."
}
