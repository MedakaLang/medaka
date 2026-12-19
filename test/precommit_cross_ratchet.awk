# Decides which lint errors block a commit in check 2 of .githooks/pre-commit.
#
# A staged file outside the cross-file scan roots that already has cross-file
# findings could otherwise never be committed (MedakaLang/medaka#5585). A
# cross-file error that involves such a file blocks only when the same error is
# absent from the lint of the file as each parent of the commit has it: HEAD,
# and during a merge each commit being merged in. Every other error blocks
# exactly as before: one in a staged file, one in the cross-file section that
# involves no staged file outside the roots, and one with no location.
#
# Input (the file operand): the lint output of the staged tree.
# Variables, each set with -v:
#   staged    " f1 f2 " every staged file that was linted, space-padded
#   outroot   " g1 g2 " the staged files among them that lie outside the roots
#   headfile  the lint outputs with a parent's blobs in those files' place, one
#             per parent, space-separated; "" when there is none
#   prefix    for each of them in the same order, the directory prefix (with
#             trailing slash) its blobs were written under, removed from every
#             path of that output
#
# Output, one line per fact:
#   B <loc>   a blocking error; <loc> is FILE:LINE:COL, or a note when the
#             error has no location
#   P <file>  an error passed over as already present in a parent; <file> is a
#             staged file outside the roots it involves, the one it is located
#             in when that is one
#   I <file>  an error that involves that file, whether or not it was passed
#             over, once per staged file outside the roots it involves; the hook
#             lints the parents' blobs of exactly these files, so a pair between
#             two of them is found again in a parent
#
# Two errors are the same when their lines agree after the :LINE:COL of the
# location and the prefix are removed, so an edit that only moves a function
# changes nothing. Equal lines are counted: each staged error consumes one
# earlier error, and a line counts as many times as the parent that prints it
# most often.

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

# the staged files outside the roots that an error at `file` with message `rest`
# involves, in inv[1..n] with `file` first when it is one of them; returns n
function involved(file, rest, inv,   i, n) {
  n = 0
  for (i = 1; i <= nout; i++)
    if (file == oarr[i]) inv[++n] = oarr[i]
  for (i = 1; i <= nout; i++)
    if (file != oarr[i] && mentions(rest, oarr[i])) inv[++n] = oarr[i]
  return n
}

function located(s) { return s ~ /:[0-9]+:[0-9]+:$/ }

function errfile(loc) { sub(/:[0-9]+:[0-9]+:?$/, "", loc); return loc }

function errrest(line,   r) { r = line; sub(/^error: [^ ]* /, "", r); return r }

BEGIN {
  nout = split(outroot, oarr, " ")
  nhead = split(headfile, hfile, " ")
  split(prefix, hprefix, " ")
  for (h = 1; h <= nhead; h++) {
    split("", seen)
    headcross = 0
    while ((getline line < hfile[h]) > 0) {
      if (line ~ /^cross-file:$/) headcross = 1
      if (!headcross || line !~ /^error: /) continue
      line = strip(line, hprefix[h])
      split(line, hw, " ")
      if (!located(hw[2])) continue
      k = errfile(hw[2]) " " errrest(line)
      if (++seen[k] > headcount[k]) headcount[k] = seen[k]
    }
    close(hfile[h])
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
  n = involved(file, rest, inv)
  if (n == 0) { print "B " loc; next }
  for (i = 1; i <= n; i++) print "I " inv[i]
  k = file " " rest
  if (headcount[k] > 0) { headcount[k]--; print "P " inv[1] }
  else print "B " loc
}
