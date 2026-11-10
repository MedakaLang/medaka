#!/bin/sh
# Copy the runtime with external allocator declarations for instrumented probes.
# Disable version-specific inline paths and require both fallback definitions;
# a runtime signature/layout change must fail before a probe links silently.
set -u
awk '
  /^#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2$/ {
    print "#if 0 /* census: inline allocator off */"
    conditions++
    next
  }
  /^void \*mdk_alloc(_atomic)?\(long long n\) \{/ {
    line = $0
    sub(/ \{.*/, ";", line)
    print line
    definitions++
    skipping = ($0 !~ /}[[:space:]]*$/)
    next
  }
  skipping {
    if ($0 ~ /^}[[:space:]]*$/) skipping = 0
    next
  }
  { print }
  END {
    if (definitions != 2 || conditions < 1 || skipping) {
      print "rt_copy: allocator definitions or inline guards changed" > "/dev/stderr"
      exit 1
    }
  }
' "$1" > "$2"
