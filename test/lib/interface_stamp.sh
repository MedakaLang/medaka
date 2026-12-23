# interface_stamp.sh: when a build may leave the stdlib's interface files as they are.
#
# Every build ends by writing the .mdki, .mdke and .mdkd file of each stdlib module
# (`medaka interface write --stdlib`), which checks the whole stdlib. The files are a
# function of the binary that writes them and of the sources, so the write is skipped
# in one state only: the same binary wrote them from the same sources and nothing
# below the stdlib directory changed since. The stamp records the first two and the
# number of files; its own time decides the third. A missing, emptied or added file
# changes the count, and a rewritten one is newer than the stamp.
#
# The same fact lets a set of files be kept: what one binary writes from given
# sources names no path, so it is good in any tree that holds that binary and those
# sources. The second half of this file keeps such sets in the build cache.
#
# Sourced, never run, after test/lib/emitter_fingerprint.sh (HASH_KIND, hash_stream).
# Tested by test/diff_compiler_preflight_base.sh.

# iface_identity STDLIB BINARY SOURCES: the line a stamp holds. SOURCES is the digest
# of the sources BINARY was built from.
iface_identity() {
  printf '%s %s %s\n' "$3" "$(hash_stream < "$2" | cut -d' ' -f1)" \
    "$(find "$1" -type f \( -name '*.mdki' -o -name '*.mdke' -o -name '*.mdkd' \) 2>/dev/null | wc -l | tr -d ' ')"
}

# iface_fresh STAMP STDLIB BINARY SOURCES: true when the write would change nothing.
# Never true under the cksum floor, which is too weak to tell two binaries apart, or
# with no SOURCES, which is a binary whose sources moved while it was built.
iface_fresh() {
  [ "$HASH_KIND" != cksum ] && [ -n "$4" ] && [ -s "$1" ] && [ -f "$3" ] || return 1
  [ "$(cat "$1")" = "$(iface_identity "$2" "$3" "$4")" ] || return 1
  [ -z "$(find "$2" -newer "$1" 2>/dev/null | head -n 1)" ]
}

# iface_stamp STAMP STDLIB BINARY SOURCES: record a write that just succeeded.
iface_stamp() {
  [ -n "$4" ] || return 0
  iface_identity "$2" "$3" "$4" > "$1.new.$$" && mv "$1.new.$$" "$1"
}

# ---- A binary's set of files, kept in the build cache --------------------------
#
# An entry is <key>.tgz and <key>.tgz.sha, the digest of exactly those bytes, which
# is published after them and checked before they are unpacked.

# iface_key CACHE BINARY SOURCES: the name of the set BINARY writes from SOURCES.
# Prints nothing when no set may be kept or taken: no CACHE, the cksum floor, or no
# SOURCES.
iface_key() {
  [ -n "$1" ] && [ -n "$3" ] && [ "$HASH_KIND" != cksum ] || return 0
  _ik="$(hash_stream < "$2" 2>/dev/null | cut -d' ' -f1)"
  [ -n "$_ik" ] || return 0
  printf 'iface-%s\n' "$(printf '%s %s\n' "$3" "$_ik" | hash_stream | cut -d' ' -f1)"
}

# iface_restore CACHE KEY STDLIB: unpack the kept set over STDLIB's interface files,
# which are the paths the write would have written. False when there is no whole
# entry, and when unpacking stops part of the way: the caller then writes them all.
iface_restore() {
  [ -n "$2" ] || return 1
  _ir="$1/$2.tgz"
  [ -f "$_ir" ] && [ -f "$_ir.sha" ] || return 1
  if [ "$(hash_stream < "$_ir" 2>/dev/null | cut -d' ' -f1)" != "$(cat "$_ir.sha" 2>/dev/null)" ]; then
    rm -f "$_ir" "$_ir.sha"
    return 1
  fi
  ( cd "$3" && gzip -dc "$_ir" | tar -xf - ) 2>/dev/null || return 1
  touch "$_ir" "$_ir.sha" 2>/dev/null || true
  return 0
}

# iface_store CACHE KEY STDLIB MAX: keep the set STDLIB holds, which a binary has
# just written, and drop all but the MAX sets used last. Silent and never false: a
# cache that cannot be written fails no build.
iface_store() {
  [ -n "$2" ] || return 0
  mkdir -p "$1" 2>/dev/null || return 0
  _is="$1/$2.tgz"
  [ -f "$_is" ] && [ -f "$_is.sha" ] && return 0
  rm -f "$_is.new.$$" "$_is.sha.new.$$"
  # Compressed, and lightly: a set is some 20 MB of text that packs to a quarter.
  ( cd "$3" \
      && find . -type f \( -name '*.mdki' -o -name '*.mdke' -o -name '*.mdkd' \) -print | LC_ALL=C sort \
        | tar -cf - -T - | gzip -1 > "$_is.new.$$" ) 2>/dev/null \
    || { rm -f "$_is.new.$$"; return 0; }
  _ih="$(hash_stream < "$_is.new.$$" 2>/dev/null | cut -d' ' -f1)"
  [ -n "$_ih" ] && printf '%s\n' "$_ih" > "$_is.sha.new.$$" 2>/dev/null \
    || { rm -f "$_is.new.$$" "$_is.sha.new.$$"; return 0; }
  rm -f "$_is.sha"
  mv "$_is.new.$$" "$_is" 2>/dev/null && mv "$_is.sha.new.$$" "$_is.sha" 2>/dev/null \
    || { rm -f "$_is.new.$$" "$_is.sha.new.$$"; return 0; }
  ls -t "$1"/iface-*.tgz 2>/dev/null | awk -v n="$4" 'NR > n' \
    | while IFS= read -r _e; do rm -f "$_e" "$_e.sha"; done
  return 0
}
