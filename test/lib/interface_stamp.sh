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
