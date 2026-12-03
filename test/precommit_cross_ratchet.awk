# Decides which lint errors block a commit in check 2 of .githooks/pre-commit.
#
# A staged file outside the cross-file scan roots that already has cross-file
# findings at HEAD could otherwise never be committed (MedakaLang/medaka#5585).
# A cross-file error that involves such a file blocks only when the same error
# is absent from the lint of that file's HEAD blob. Every other error blocks
# exactly as before: one in a staged file, one in the cross-file section that
# involves no staged file outside the roots, and one with no location.
#
# Input (the file operand): the lint output of the staged tree.
# Variables, each set with -v:
#   staged    " f1 f2 " every staged file that was linted, space-padded
#   outroot   " g1 g2 " the staged files among them that lie outside the roots
#   headfile  the lint output with the HEAD blobs in those files' place, or ""
#   prefix    the directory prefix (with trailing slash) the HEAD blobs were
#             written under, removed from every path of headfile
#
# Output, one line per fact:
#   B <loc>   a blocking error; <loc> is FILE:LINE:COL, or a note when the
#             error has no location
#   P <file>  an error passed over as already present at HEAD; <file> is the
#             staged file outside the roots it involves
#   I <file>  an error that involves that file, whether or not it was passed
#             over; the hook lints HEAD blobs only for these files
#
# Two errors are the same when their lines agree after the :LINE:COL of the
# location and the prefix are removed, so an edit that only moves a function
# changes nothing. Equal lines are counted: each staged error consumes one
# HEAD error.

function strip(s, p,   i) {
  if (p == "") return s
  while ((i = index(s, p)) > 0) s = substr(s, 1, i - 1) substr(s, i + length(p))
  return s
}

function pathchar(c) { return c ~ /[-A-Za-z0-9_\/]/ }

# f occurs in text as a whole path, not as part of a longer one
function mentions(text, f,   pos, off, b, a) {
  off = 0
  while ((pos = index(substr(text, off + 1), f)) > 0) {
    pos += off
    b = (pos == 1) ? " " : substr(text, pos - 1, 1)
    a = substr(text, pos + length(f), 1)
    if (!pathchar(b) && (a == "" || !pathchar(a))) return 1
    off = pos
  }
  return 0
}

# the staged file outside the roots that an error at `file` with message `rest`
# involves, or ""
function involved(file, rest,   i) {
  for (i = 1; i <= nout; i++)
    if (file == oarr[i] || mentions(rest, oarr[i])) return oarr[i]
  return ""
}

function located(s) { return s ~ /:[0-9]+:[0-9]+:$/ }

function errfile(loc) { sub(/:[0-9]+:[0-9]+:?$/, "", loc); return loc }

function errrest(line,   r) { r = line; sub(/^error: [^ ]* /, "", r); return r }

BEGIN {
  nout = split(outroot, oarr, " ")
  if (headfile != "") {
    while ((getline line < headfile) > 0) {
      if (line ~ /^cross-file:$/) headcross = 1
      if (!headcross || line !~ /^error: /) continue
      line = strip(line, prefix)
      split(line, hw, " ")
      if (!located(hw[2])) continue
      headcount[errfile(hw[2]) " " errrest(line)]++
    }
    close(headfile)
  }
}

/^cross-file:$/ { cross = 1 }

/^error: / {
  if (!located($2)) { print "B (finding without a location)"; next }
  loc = $2
  sub(/:$/, "", loc)
  file = errfile(loc)
  if (!cross) {
    if (index(staged, " " file " ") > 0) print "B " loc
    next
  }
  rest = errrest($0)
  inv = involved(file, rest)
  if (inv == "") { print "B " loc; next }
  print "I " inv
  k = file " " rest
  if (headcount[k] > 0) { headcount[k]--; print "P " inv }
  else print "B " loc
}
