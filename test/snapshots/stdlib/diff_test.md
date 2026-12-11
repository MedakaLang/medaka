# META
source_lines=745
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/diff.mdk`: the edit script, and the unified format
-- against what `diff -u` prints for the same files.

import diff.{
  Edit(..),
  editScript,
  unified,
  shortestWithin,
  splitLines,
  annotate,
  runs,
  hunks,
  renderHunk,
}
import list.{take, drop}
import string.{concat, split, startsWith, stripPrefix}
import test.{Expectation, expectEqual, expectEach, expectNotEqual}

row : String -> Int -> String -> String -> String -> (String, Expectation)
row label ctx a b expected =
  (label, expectEqual expected (unified ctx ("A", a) ("B", b)))

-- # The edit script

test "empty, equal and disjoint inputs" = expectEach [
  ("both empty", expectEqual [] (editScript ([] : List Int) [])),
  ("equal", expectEqual [Keep 1, Keep 2] (editScript [1, 2] [1, 2])),
  ("only deletions", expectEqual [Delete 1, Delete 2] (editScript [1, 2] [])),
  ("only insertions", expectEqual [Insert 1, Insert 2] (editScript [] [1, 2])),
  (
    "disjoint: deletions first",
    expectEqual [Delete 1, Delete 2, Insert 3] (editScript [1, 2] [3]),
  ),
]

test "a change is its deletions, then its insertions" = expectEach [
  (
    "replace",
    expectEqual
      [Keep 1, Delete 2, Insert 9, Keep 3]
      (editScript [1, 2, 3] [1, 9, 3]),
  ),
  (
    "swap",
    expectEqual [Delete 1, Keep 2, Insert 1] (editScript [1, 2] [2, 1]),
  ),
  (
    "block",
    expectEqual
      [Keep 0, Delete 1, Delete 2, Insert 7, Insert 8, Insert 9, Keep 5]
      (editScript [0, 1, 2, 5] [0, 7, 8, 9, 5]),
  ),
]

test "the script is shortest on a known case" =
  expectEqual 4 (length (editScript [1, 2, 3, 4, 5, 6] [2, 4, 6, 8]) - 3)

-- # The unified format

test "the measured cases, byte for byte as the diff tool prints them" = expectEach
  [
    row
      "empty to three lines"
      3
      ""
      "a\nb\nc\n"
      "--- A\n+++ B\n@@ -0,0 +1,3 @@\n+a\n+b\n+c\n",
    row
      "three lines to empty"
      3
      "a\nb\nc\n"
      ""
      "--- A\n+++ B\n@@ -1,3 +0,0 @@\n-a\n-b\n-c\n",
    row
      "final newline dropped on the new side"
      3
      "a\nb\nc\n"
      "a\nb\nc"
      "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n+c\n\\ No newline at end of file\n",
    row
      "insertion at the start"
      3
      "a\nb\nc\n"
      "x\na\nb\nc\n"
      "--- A\n+++ B\n@@ -1,3 +1,4 @@\n+x\n a\n b\n c\n",
    row
      "insertion at the end"
      3
      "a\nb\nc\n"
      "a\nb\nc\ny\n"
      "--- A\n+++ B\n@@ -1,3 +1,4 @@\n a\n b\n c\n+y\n",
    row
      "swapped lines, deletion first"
      3
      "a\nb\n"
      "b\na\n"
      "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-a\n b\n+a\n",
    row "equal texts" 3 "a\nb\n" "a\nb\n" "",
  ]

test "a missing final newline" = expectEach [
  row
    "on the old side"
    3
    "a\nb\nc"
    "a\nb\nc\n"
    "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+c\n",
  row
    "on the old side, last line changed"
    3
    "a\nb\nc"
    "a\nb\nd\n"
    "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+d\n",
  row
    "on both sides, last line changed"
    3
    "a\nb\nc"
    "a\nb\nd"
    "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+d\n\\ No newline at end of file\n",
  row "on both sides, equal" 3 "a\nb\nc" "a\nb\nc" "",
  row
    "one line each, only the newline differs"
    3
    "a"
    "a\n"
    "--- A\n+++ B\n@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+a\n",
  row
    "one line each, different"
    3
    "a"
    "b"
    "--- A\n+++ B\n@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b\n\\ No newline at end of file\n",
]

test "single lines and counts of one" = expectEach [
  row "one line replaced" 3 "a\n" "b\n" "--- A\n+++ B\n@@ -1 +1 @@\n-a\n+b\n",
  row
    "one line then two"
    3
    "a\n"
    "a\nb\n"
    "--- A\n+++ B\n@@ -1 +1,2 @@\n a\n+b\n",
  row
    "empty to one unterminated line"
    3
    ""
    "x"
    "--- A\n+++ B\n@@ -0,0 +1 @@\n+x\n\\ No newline at end of file\n",
  row
    "one unterminated line to empty"
    3
    "x"
    ""
    "--- A\n+++ B\n@@ -1 +0,0 @@\n-x\n\\ No newline at end of file\n",
]

test "changes in the middle" = expectEach [
  row
    "one line in the middle"
    3
    "1\n2\n3\n4\n5\n6\n7\n"
    "1\n2\n3\nX\n5\n6\n7\n"
    "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n",
  row
    "deletions then insertions"
    3
    "1\n2\n3\n4\n5\n"
    "1\nA\nB\nC\n5\n"
    "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n-2\n-3\n-4\n+A\n+B\n+C\n 5\n",
  row
    "more deletions than insertions"
    3
    "1\n2\n3\n4\n5\n"
    "1\nA\n5\n"
    "--- A\n+++ B\n@@ -1,5 +1,3 @@\n 1\n-2\n-3\n-4\n+A\n 5\n",
  row
    "pure insertions"
    3
    "1\n5\n"
    "1\nA\nB\nC\n5\n"
    "--- A\n+++ B\n@@ -1,2 +1,5 @@\n 1\n+A\n+B\n+C\n 5\n",
  row
    "CR is content"
    3
    "a\r\nb\r\n"
    "a\r\nc\r\n"
    "--- A\n+++ B\n@@ -1,2 +1,2 @@\n a\r\n-b\r\n+c\r\n",
]

test "two changes with a gap between them, context 0" = expectEach [
  row
    "gap 0"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4,2 +4,2 @@\n-4\n-5\n+X\n+Y\n",
  row
    "gap 1"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -6 +6 @@\n-6\n+Y\n",
  row
    "gap 2"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -7 +7 @@\n-7\n+Y\n",
  row
    "gap 3"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -8 +8 @@\n-8\n+Y\n",
  row
    "gap 4"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -9 +9 @@\n-9\n+Y\n",
  row
    "gap 5"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -10 +10 @@\n-10\n+Y\n",
  row
    "gap 6"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -11 +11 @@\n-11\n+Y\n",
  row
    "gap 7"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -12 +12 @@\n-12\n+Y\n",
  row
    "gap 8"
    0
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -13 +13 @@\n-13\n+Y\n",
]

test "two changes with a gap between them, context 1" = expectEach [
  row
    "gap 0"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,4 +3,4 @@\n 3\n-4\n-5\n+X\n+Y\n 6\n",
  row
    "gap 1"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,5 +3,5 @@\n 3\n-4\n+X\n 5\n-6\n+Y\n 7\n",
  row
    "gap 2"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,6 +3,6 @@\n 3\n-4\n+X\n 5\n 6\n-7\n+Y\n 8\n",
  row
    "gap 3"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -7,3 +7,3 @@\n 7\n-8\n+Y\n 9\n",
  row
    "gap 4"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -8,3 +8,3 @@\n 8\n-9\n+Y\n 10\n",
  row
    "gap 5"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -9,3 +9,3 @@\n 9\n-10\n+Y\n 11\n",
  row
    "gap 6"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -10,3 +10,3 @@\n 10\n-11\n+Y\n 12\n",
  row
    "gap 7"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -11,3 +11,3 @@\n 11\n-12\n+Y\n 13\n",
  row
    "gap 8"
    1
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -12,3 +12,3 @@\n 12\n-13\n+Y\n 14\n",
]

test "two changes with a gap between them, context 3" = expectEach [
  row
    "gap 0"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,8 +1,8 @@\n 1\n 2\n 3\n-4\n-5\n+X\n+Y\n 6\n 7\n 8\n",
  row
    "gap 1"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,9 +1,9 @@\n 1\n 2\n 3\n-4\n+X\n 5\n-6\n+Y\n 7\n 8\n 9\n",
  row
    "gap 2"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,10 +1,10 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n-7\n+Y\n 8\n 9\n 10\n",
  row
    "gap 3"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,11 +1,11 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n-8\n+Y\n 9\n 10\n 11\n",
  row
    "gap 4"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,12 +1,12 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n-9\n+Y\n 10\n 11\n 12\n",
  row
    "gap 5"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,13 +1,13 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n 9\n-10\n+Y\n 11\n 12\n 13\n",
  row
    "gap 6"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,14 +1,14 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n 9\n 10\n-11\n+Y\n 12\n 13\n 14\n",
  row
    "gap 7"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n@@ -9,7 +9,7 @@\n 9\n 10\n 11\n-12\n+Y\n 13\n 14\n 15\n",
  row
    "gap 8"
    3
    "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"
    "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"
    "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n@@ -10,7 +10,7 @@\n 10\n 11\n 12\n-13\n+Y\n 14\n 15\n 16\n",
]

test "context larger than the file" = expectEach [
  row
    "context 0"
    0
    "1\n2\n3\n4\n5\n"
    "1\n2\nX\n4\n5\n"
    "--- A\n+++ B\n@@ -3 +3 @@\n-3\n+X\n",
  row
    "context 1"
    1
    "1\n2\n3\n4\n5\n"
    "1\n2\nX\n4\n5\n"
    "--- A\n+++ B\n@@ -2,3 +2,3 @@\n 2\n-3\n+X\n 4\n",
  row
    "context 3"
    3
    "1\n2\n3\n4\n5\n"
    "1\n2\nX\n4\n5\n"
    "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n 2\n-3\n+X\n 4\n 5\n",
  row
    "context 100"
    100
    "1\n2\n3\n4\n5\n"
    "1\n2\nX\n4\n5\n"
    "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n 2\n-3\n+X\n 4\n 5\n",
]

-- # Laws

-- Small alphabets make long common subsequences likely.
small : List Int -> List Int
small xs = map (x => if x < 0 then (0 - x) % 3 else x % 3) (take 7 xs)

-- The script read forwards yields the new list, read backwards the old one.
newSide : List (Edit a) -> List a
newSide script = flatMap pickNew script

pickNew : Edit a -> List a
pickNew (Keep x) = [x]
pickNew (Insert x) = [x]
pickNew (Delete _) = []

oldSide : List (Edit a) -> List a
oldSide script = flatMap pickOld script

pickOld : Edit a -> List a
pickOld (Keep x) = [x]
pickOld (Delete x) = [x]
pickOld (Insert _) = []

keeps : List (Edit a) -> Int
keeps script = length (flatMap pickKeep script)

pickKeep : Edit a -> List a
pickKeep (Keep x) = [x]
pickKeep _ = []

-- Length of the longest common subsequence, by the defining recursion.
lcsLength : List Int -> List Int -> Int
lcsLength [] _ = 0
lcsLength _ [] = 0
lcsLength (x :: xs) (y :: ys)
  | x == y = 1 + lcsLength xs ys
  | otherwise = max (lcsLength xs (y :: ys)) (lcsLength (x :: xs) ys)

prop "the new side of the script is the second list" (xs : List Int) (ys : List Int) =
  newSide (editScript (small xs) (small ys)) == small ys

prop "the old side of the script is the first list" (xs : List Int) (ys : List Int) =
  oldSide (editScript (small xs) (small ys)) == small xs

prop "the Keeps are a longest common subsequence" (xs : List Int) (ys : List Int) =
  keeps (editScript (small xs) (small ys)) == lcsLength (small xs) (small ys)

prop "the script has no more edits than the shortest possible" (xs : List Int) (ys : List Int) =
  length (editScript (small xs) (small ys))
    == length (small xs) + length (small ys) - lcsLength (small xs) (small ys)

-- Lines for the text laws: one letter per element, each ended by LF.
textOf : List Int -> String
textOf xs = concat (map (x => "\{x}\n") (small xs))

prop "unified is empty exactly when the texts are equal" (xs : List Int) (ys : List Int) =
  unified 2 ("A", textOf xs) ("B", textOf ys) == "" == (small xs == small ys)

test "unified is empty for equal texts, including ones without a final newline" = expectEach
  [
    ("with", expectEqual "" (unified 3 ("A", "a\nb\n") ("B", "a\nb\n"))),
    ("without", expectEqual "" (unified 3 ("A", "a\nb") ("B", "a\nb"))),
    ("empty", expectEqual "" (unified 3 ("A", "") ("B", ""))),
  ]

test "texts that differ only in the final newline are not equal" =
  expectNotEqual "" (unified 3 ("A", "a") ("B", "a\n"))

-- # A search that is cut in two

-- Up to twelve elements from a small alphabet, so that common subsequences
-- exist and a search of one or two edits is far too short for them.
medium : List Int -> List Int
medium xs = map (x => if x < 0 then (0 - x) % 3 else x % 3) (take 12 xs)

prop "a bound of 1: the new side of the script is the second list" (xs : List Int) (ys : List Int) =
  newSide (shortestWithin 1 (medium xs) (medium ys)) == medium ys

prop "a bound of 1: the old side of the script is the first list" (xs : List Int) (ys : List Int) =
  oldSide (shortestWithin 1 (medium xs) (medium ys)) == medium xs

prop "a bound of 1: the Keeps are a longest common subsequence" (xs : List Int) (ys : List Int) =
  keeps (shortestWithin 1 (medium xs) (medium ys))
    == lcsLength (medium xs) (medium ys)

prop "a bound of 1: the script has no more edits than the shortest possible" (xs : List Int) (ys : List Int) =
  length (shortestWithin 1 (medium xs) (medium ys))
    == length (medium xs)
      + length (medium ys)
      - lcsLength (medium xs) (medium ys)

prop "a bound of 2: the new side of the script is the second list" (xs : List Int) (ys : List Int) =
  newSide (shortestWithin 2 (medium xs) (medium ys)) == medium ys

prop "a bound of 2: the old side of the script is the first list" (xs : List Int) (ys : List Int) =
  oldSide (shortestWithin 2 (medium xs) (medium ys)) == medium xs

prop "a bound of 2: the Keeps are a longest common subsequence" (xs : List Int) (ys : List Int) =
  keeps (shortestWithin 2 (medium xs) (medium ys))
    == lcsLength (medium xs) (medium ys)

prop "a bound of 2: the script has no more edits than the shortest possible" (xs : List Int) (ys : List Int) =
  length (shortestWithin 2 (medium xs) (medium ys))
    == length (medium xs)
      + length (medium ys)
      - lcsLength (medium xs) (medium ys)

test "inputs far apart are split under the real bound" =
  let a = [1..=520]
  let b = [1001..=1520]
  let script = editScript a b
  expectEach [
    ("every element is an edit", expectEqual 1040 (length script)),
    ("the old side", expectEqual a (oldSide script)),
    ("the new side", expectEqual b (newSide script)),
  ]

test "inputs that share half their elements are split under the real bound" =
  let a = [1..=1200]
  let b = filter (x => x % 2 == 1) a ++ [2001..=2600]
  let script = editScript a b
  expectEach [
    ("the odd numbers are kept", expectEqual 600 (keeps script)),
    ("the rest are edits", expectEqual 1800 (length script)),
    ("the old side", expectEqual a (oldSide script)),
    ("the new side", expectEqual b (newSide script)),
  ]

-- # Common prefix and suffix

test "a shared prefix, suffix, or both" = expectEach [
  (
    "prefix",
    expectEqual
      (map Keep [1..=40] ++ [Delete 100, Insert 200])
      (editScript ([1..=40] ++ [100]) ([1..=40] ++ [200])),
  ),
  (
    "suffix",
    expectEqual
      ([Delete 100, Insert 200] ++ map Keep [1..=40])
      (editScript (100 :: [1..=40]) (200 :: [1..=40])),
  ),
  (
    "both",
    expectEqual
      (map Keep [1..=20] ++ [Delete 100, Insert 200] ++ map Keep [21..=40])
      (editScript
        ([1..=20] ++ [100] ++ [21..=40])
        ([1..=20] ++ [200] ++ [21..=40])),
  ),
]

test "one input is a prefix or a suffix of the other" = expectEach [
  (
    "prefix, second longer",
    expectEqual
      [Keep 1, Keep 2, Keep 3, Insert 4, Insert 5]
      (editScript [1, 2, 3] [1, 2, 3, 4, 5]),
  ),
  (
    "prefix, first longer",
    expectEqual
      [Keep 1, Keep 2, Delete 3, Delete 4]
      (editScript [1, 2, 3, 4] [1, 2]),
  ),
  (
    "suffix, second longer",
    expectEqual
      [Insert 7, Insert 8, Keep 1, Keep 2]
      (editScript [1, 2] [7, 8, 1, 2]),
  ),
  (
    "suffix, first longer",
    expectEqual [Delete 7, Keep 1, Keep 2] (editScript [7, 1, 2] [1, 2]),
  ),
  (
    "the prefix and the suffix would overlap",
    expectEqual [Keep 1, Keep 1, Delete 1] (editScript [1, 1, 1] [1, 1]),
  ),
  (
    "the first is empty and the second is not",
    expectEqual [Insert 1] (editScript [] [1]),
  ),
]

prop "a shared prefix and suffix are kept and the middles are compared" (p : List Int) (x : List Int) (y : List Int) (s : List Int) =
  let pre = small p
  let suf = small s
  let script = editScript (pre ++ small x ++ suf) (pre ++ small y ++ suf)
  oldSide script == pre ++ small x ++ suf
    && newSide script == pre ++ small y ++ suf
    && keeps script >= length pre + length suf
    && length script
      == length pre
        + length suf
        + length (small x)
        + length (small y)
        - lcsLength (small x) (small y)

-- # Lines with no partner

-- `unified` on the general path: every line takes part in the search.
generalUnified : Int -> String -> String -> String
generalUnified ctx a b =
  if a == b then
    ""
  else
    let script = editScript (splitLines a) (splitLines b)
    let hs = hunks (if ctx < 0 then 0 else ctx) (runs (annotate script 0 0 []))
    concat ("--- A\n+++ B\n" :: map renderHunk hs)

-- Lines drawn from two overlapping alphabets, so some lines of each text have
-- no partner in the other.
textFrom : Int -> List Int -> String
textFrom base xs =
  concat
    (map
      (x => "\{base + (if x < 0 then (0 - x) % 4 else x % 4)}\n")
      (take 9 xs))

-- Where lines have no partner, the search sees a different problem, and among
-- several shortest scripts it may pick another than the general path does, so
-- the two results agree on how many lines they delete and insert and on both
-- texts, not on which of two equal lines is kept. The one-hunk context makes
-- every line appear.
agreesWithGeneral : String -> String -> Bool
agreesWithGeneral a b =
  let result = unified 100 ("A", a) ("B", b)
  let general = generalUnified 100 a b
  signed "-" result == signed "-" general
    && signed "+" result == signed "+" general
    && (a == b || sideOf [" ", "-"] result == splitLines a)
    && (a == b || sideOf [" ", "+"] result == splitLines b)

prop "unified is as short as the general path and reproduces both texts, lines with no partner on both sides" (xs : List Int) (ys : List Int) =
  agreesWithGeneral (textFrom 0 xs) (textFrom 2 ys)

prop "unified is as short as the general path and reproduces both texts, partly shared lines" (xs : List Int) (ys : List Int) =
  agreesWithGeneral (textFrom 0 xs) (textFrom 1 ys)

prop "unified is as short as the general path and reproduces both texts, one alphabet" (xs : List Int) (ys : List Int) =
  agreesWithGeneral (textFrom 0 xs) (textFrom 0 ys)

-- The lines of a result that start with one of `signs`, without the sign.
sideOf : List String -> String -> List String
sideOf signs result = flatMap (stripSigns signs) (drop 3 (split "\n" result))

stripSigns : List String -> String -> List String
stripSigns [] _ = []
stripSigns (sign :: rest) line = match stripPrefix sign line
  Some content => ["\{content}\n"]
  None => stripSigns rest line

test "lines with no partner at the start, the middle and the end" = expectEach [
  row
    "at the start"
    3
    "x\na\nb\n"
    "a\nb\n"
    "--- A\n+++ B\n@@ -1,3 +1,2 @@\n-x\n a\n b\n",
  row
    "at the start of the new side"
    3
    "a\nb\n"
    "y\na\nb\n"
    "--- A\n+++ B\n@@ -1,2 +1,3 @@\n+y\n a\n b\n",
  row
    "in the middle"
    3
    "a\nx\nb\n"
    "a\ny\nb\n"
    "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n-x\n+y\n b\n",
  row
    "at the end"
    3
    "a\nb\nx\n"
    "a\nb\ny\nz\n"
    "--- A\n+++ B\n@@ -1,3 +1,4 @@\n a\n b\n-x\n+y\n+z\n",
  row
    "all three places"
    1
    "x\na\nx2\nb\nx3\n"
    "a\ny\nb\ny2\n"
    "--- A\n+++ B\n@@ -1,5 +1,4 @@\n-x\n a\n-x2\n+y\n b\n-x3\n+y2\n",
  row
    "the new side has two equal lines, the later is kept"
    0
    "0\n2\n"
    "2\n2\n"
    "--- A\n+++ B\n@@ -1 +1 @@\n-0\n+2\n",
  row
    "the old side has two equal lines, the later is kept"
    3
    "3\n3\n"
    "2\n3\n"
    "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-3\n+2\n 3\n",
  row
    "insertions of a line and its partner before the match, as diff prints them"
    2
    "0\n1\n"
    "1\n0\n0\n1\n2\n"
    "--- A\n+++ B\n@@ -1,2 +1,5 @@\n+1\n+0\n 0\n 1\n+2\n",
  row
    "the match at the end of the new side, as diff prints it"
    0
    "2\n3\n0\n"
    "3\n2\n2\n3\n"
    "--- A\n+++ B\n@@ -0,0 +1,2 @@\n+3\n+2\n@@ -3 +4,0 @@\n-0\n",
  row
    "no line has a partner"
    3
    "a\nb\n"
    "c\nd\n"
    "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-a\n-b\n+c\n+d\n",
]

-- # Large inputs

-- The lines of a text of `count` lines: `tag` and the line number, with the
-- tag `odd` instead on every tenth line when `tenth` is set.
bigText : String -> String -> Bool -> Int -> String
bigText tag odd tenth count =
  concat (map (bigLine tag odd tenth) [0..=count - 1])

bigLine : String -> String -> Bool -> Int -> String
bigLine tag odd tenth i =
  if tenth && i % 10 == 0 then "\{odd}\{i}\n" else "\{tag}\{i}\n"

-- The number of lines of the result that start with `sign`, header lines apart.
signed : String -> String -> Int
signed sign result = count (isChange sign) (split "\n" result)

isChange : String -> String -> Bool
isChange sign l =
  startsWith sign l && not (startsWith "---" l) && not (startsWith "+++" l)

test "every line of 20,000 changed" =
  let result =
    unified
      3
      ("A", bigText "a" "a" False 20000)
      ("B", bigText "b" "b" False 20000)
  expectEach [
    ("deletions", expectEqual 20000 (signed "-" result)),
    ("insertions", expectEqual 20000 (signed "+" result)),
  ]

test "every tenth line of 20,000 changed" =
  let result =
    unified
      3
      ("A", bigText "a" "x" True 20000)
      ("B", bigText "a" "y" True 20000)
  expectEach [
    ("deletions", expectEqual 2000 (signed "-" result)),
    ("insertions", expectEqual 2000 (signed "+" result)),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("diff") ((mem "Edit" true) (mem "editScript" false) (mem "unified" false) (mem "shortestWithin" false) (mem "splitLines" false) (mem "annotate" false) (mem "runs" false) (mem "hunks" false) (mem "renderHunk" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "drop" false))))
(DUse false (UseGroup ("string") ((mem "concat" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectEqual" false) (mem "expectEach" false) (mem "expectNotEqual" false))))
(DTypeSig false "row" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Expectation"))))))))
(DFunDef false "row" ((PVar "label") (PVar "ctx") (PVar "a") (PVar "b") (PVar "expected")) (ETuple (EVar "label") (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EApp (EApp (EVar "unified") (EVar "ctx")) (ETuple (ELit (LString "A")) (EVar "a"))) (ETuple (ELit (LString "B")) (EVar "b"))))))
(DTest false "empty, equal and disjoint inputs" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "both empty")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "editScript") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EListLit)))) (ETuple (ELit (LString "equal")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "only deletions")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit)))) (ETuple (ELit (LString "only insertions")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Insert") (ELit (LInt 1))) (EApp (EVar "Insert") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "disjoint: deletions first")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 3))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 3)))))))))
(DTest false "a change is its deletions, then its insertions" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "replace")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 9))) (EApp (EVar "Keep") (ELit (LInt 3))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 3)))))) (ETuple (ELit (LString "swap")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 1))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))) (ETuple (ELit (LString "block")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 0))) (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 7))) (EApp (EVar "Insert") (ELit (LInt 8))) (EApp (EVar "Insert") (ELit (LInt 9))) (EApp (EVar "Keep") (ELit (LInt 5))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5)))) (EListLit (ELit (LInt 0)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 5)))))))))
(DTest false "the script is shortest on a known case" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EBinOp "-" (EApp (EVar "length") (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)) (ELit (LInt 8))))) (ELit (LInt 3)))))
(DTest false "the measured cases, byte for byte as the diff tool prints them" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "empty to three lines"))) (ELit (LInt 3))) (ELit (LString ""))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "--- A\n+++ B\n@@ -0,0 +1,3 @@\n+a\n+b\n+c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "three lines to empty"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString ""))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +0,0 @@\n-a\n-b\n-c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "final newline dropped on the new side"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "a\nb\nc"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n+c\n\\ No newline at end of file\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "insertion at the start"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "x\na\nb\nc\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,4 @@\n+x\n a\n b\n c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "insertion at the end"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "a\nb\nc\ny\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,4 @@\n a\n b\n c\n+y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "swapped lines, deletion first"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "b\na\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-a\n b\n+a\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "equal texts"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "a\nb\n"))) (ELit (LString ""))))))
(DTest false "a missing final newline" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on the old side"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on the old side, last line changed"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nd\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+d\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on both sides, last line changed"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nd"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+d\n\\ No newline at end of file\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on both sides, equal"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nc"))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line each, only the newline differs"))) (ELit (LInt 3))) (ELit (LString "a"))) (ELit (LString "a\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+a\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line each, different"))) (ELit (LInt 3))) (ELit (LString "a"))) (ELit (LString "b"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b\n\\ No newline at end of file\n"))))))
(DTest false "single lines and counts of one" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line replaced"))) (ELit (LInt 3))) (ELit (LString "a\n"))) (ELit (LString "b\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-a\n+b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line then two"))) (ELit (LInt 3))) (ELit (LString "a\n"))) (ELit (LString "a\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1,2 @@\n a\n+b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "empty to one unterminated line"))) (ELit (LInt 3))) (ELit (LString ""))) (ELit (LString "x"))) (ELit (LString "--- A\n+++ B\n@@ -0,0 +1 @@\n+x\n\\ No newline at end of file\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one unterminated line to empty"))) (ELit (LInt 3))) (ELit (LString "x"))) (ELit (LString ""))) (ELit (LString "--- A\n+++ B\n@@ -1 +0,0 @@\n-x\n\\ No newline at end of file\n"))))))
(DTest false "changes in the middle" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line in the middle"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "deletions then insertions"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\nA\nB\nC\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n-2\n-3\n-4\n+A\n+B\n+C\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "more deletions than insertions"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\nA\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,3 @@\n 1\n-2\n-3\n-4\n+A\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "pure insertions"))) (ELit (LInt 3))) (ELit (LString "1\n5\n"))) (ELit (LString "1\nA\nB\nC\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,5 @@\n 1\n+A\n+B\n+C\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "CR is content"))) (ELit (LInt 3))) (ELit (LString "a\r\nb\r\n"))) (ELit (LString "a\r\nc\r\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n a\r\n-b\r\n+c\r\n"))))))
(DTest false "two changes with a gap between them, context 0" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 0"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4,2 +4,2 @@\n-4\n-5\n+X\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 1"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -6 +6 @@\n-6\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 2"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -7 +7 @@\n-7\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 3"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -8 +8 @@\n-8\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 4"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -9 +9 @@\n-9\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 5"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -10 +10 @@\n-10\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 6"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -11 +11 @@\n-11\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 7"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -12 +12 @@\n-12\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 8"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -13 +13 @@\n-13\n+Y\n"))))))
(DTest false "two changes with a gap between them, context 1" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 0"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,4 +3,4 @@\n 3\n-4\n-5\n+X\n+Y\n 6\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 1"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,5 +3,5 @@\n 3\n-4\n+X\n 5\n-6\n+Y\n 7\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 2"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,6 +3,6 @@\n 3\n-4\n+X\n 5\n 6\n-7\n+Y\n 8\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 3"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -7,3 +7,3 @@\n 7\n-8\n+Y\n 9\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 4"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -8,3 +8,3 @@\n 8\n-9\n+Y\n 10\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 5"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -9,3 +9,3 @@\n 9\n-10\n+Y\n 11\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 6"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -10,3 +10,3 @@\n 10\n-11\n+Y\n 12\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 7"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -11,3 +11,3 @@\n 11\n-12\n+Y\n 13\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 8"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -12,3 +12,3 @@\n 12\n-13\n+Y\n 14\n"))))))
(DTest false "two changes with a gap between them, context 3" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 0"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,8 +1,8 @@\n 1\n 2\n 3\n-4\n-5\n+X\n+Y\n 6\n 7\n 8\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 1"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,9 +1,9 @@\n 1\n 2\n 3\n-4\n+X\n 5\n-6\n+Y\n 7\n 8\n 9\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 2"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,10 +1,10 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n-7\n+Y\n 8\n 9\n 10\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 3"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,11 +1,11 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n-8\n+Y\n 9\n 10\n 11\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 4"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,12 +1,12 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n-9\n+Y\n 10\n 11\n 12\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 5"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,13 +1,13 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n 9\n-10\n+Y\n 11\n 12\n 13\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 6"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,14 +1,14 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n 9\n 10\n-11\n+Y\n 12\n 13\n 14\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 7"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n@@ -9,7 +9,7 @@\n 9\n 10\n 11\n-12\n+Y\n 13\n 14\n 15\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 8"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n@@ -10,7 +10,7 @@\n 10\n 11\n 12\n-13\n+Y\n 14\n 15\n 16\n"))))))
(DTest false "context larger than the file" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 0"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -3 +3 @@\n-3\n+X\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 1"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -2,3 +2,3 @@\n 2\n-3\n+X\n 4\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 3"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n 2\n-3\n+X\n 4\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 100"))) (ELit (LInt 100))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n 2\n-3\n+X\n 4\n 5\n"))))))
(DTypeSig false "small" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "small" ((PVar "xs")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 3))) (EBinOp "%" (EVar "x") (ELit (LInt 3)))))) (EApp (EApp (EVar "take") (ELit (LInt 7))) (EVar "xs"))))
(DTypeSig false "newSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "newSide" ((PVar "script")) (EApp (EApp (EVar "flatMap") (EVar "pickNew")) (EVar "script")))
(DTypeSig false "pickNew" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickNew" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Insert" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Delete" PWild)) (EListLit))
(DTypeSig false "oldSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "oldSide" ((PVar "script")) (EApp (EApp (EVar "flatMap") (EVar "pickOld")) (EVar "script")))
(DTypeSig false "pickOld" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickOld" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Delete" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Insert" PWild)) (EListLit))
(DTypeSig false "keeps" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyCon "Int")))
(DFunDef false "keeps" ((PVar "script")) (EApp (EVar "length") (EApp (EApp (EVar "flatMap") (EVar "pickKeep")) (EVar "script"))))
(DTypeSig false "pickKeep" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickKeep" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickKeep" (PWild) (EListLit))
(DTypeSig false "lcsLength" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "lcsLength" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "lcsLength" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "lcsLength" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "lcsLength") (EVar "xs")) (EVar "ys"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "max") (EApp (EApp (EVar "lcsLength") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "the new side of the script is the second list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "newSide") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EApp (EVar "small") (EVar "ys"))))
(DProp false "the old side of the script is the first list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "oldSide") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EApp (EVar "small") (EVar "xs"))))
(DProp false "the Keeps are a longest common subsequence" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "keeps") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))))
(DProp false "the script has no more edits than the shortest possible" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "length") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EBinOp "-" (EBinOp "+" (EApp (EVar "length") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "length") (EApp (EVar "small") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys"))))))
(DTypeSig false "textOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "textOf" ((PVar "xs")) (EApp (EVar "concat") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "\n"))))) (EApp (EVar "small") (EVar "xs")))))
(DProp false "unified is empty exactly when the texts are equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EApp (EApp (EVar "unified") (ELit (LInt 2))) (ETuple (ELit (LString "A")) (EApp (EVar "textOf") (EVar "xs")))) (ETuple (ELit (LString "B")) (EApp (EVar "textOf") (EVar "ys")))) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "small") (EVar "xs")) (EApp (EVar "small") (EVar "ys")))))
(DTest false "unified is empty for equal texts, including ones without a final newline" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "with")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "a\nb\n")))) (ETuple (ELit (LString "B")) (ELit (LString "a\nb\n")))))) (ETuple (ELit (LString "without")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "a\nb")))) (ETuple (ELit (LString "B")) (ELit (LString "a\nb")))))) (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "")))) (ETuple (ELit (LString "B")) (ELit (LString "")))))))))
(DTest false "texts that differ only in the final newline are not equal" (EApp (EApp (EVar "expectNotEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "a")))) (ETuple (ELit (LString "B")) (ELit (LString "a\n"))))))
(DTypeSig false "medium" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "medium" ((PVar "xs")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 3))) (EBinOp "%" (EVar "x") (ELit (LInt 3)))))) (EApp (EApp (EVar "take") (ELit (LInt 12))) (EVar "xs"))))
(DProp false "a bound of 1: the new side of the script is the second list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "newSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "ys"))))
(DProp false "a bound of 1: the old side of the script is the first list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "oldSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "xs"))))
(DProp false "a bound of 1: the Keeps are a longest common subsequence" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "keeps") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))))
(DProp false "a bound of 1: the script has no more edits than the shortest possible" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "length") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EBinOp "-" (EBinOp "+" (EApp (EVar "length") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "length") (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys"))))))
(DProp false "a bound of 2: the new side of the script is the second list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "newSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "ys"))))
(DProp false "a bound of 2: the old side of the script is the first list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "oldSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "xs"))))
(DProp false "a bound of 2: the Keeps are a longest common subsequence" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "keeps") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))))
(DProp false "a bound of 2: the script has no more edits than the shortest possible" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "length") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EBinOp "-" (EBinOp "+" (EApp (EVar "length") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "length") (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys"))))))
(DTest false "inputs far apart are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 520)) true)) (DoLet false false (PVar "b") (ERangeList (ELit (LInt 1001)) (ELit (LInt 1520)) true)) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "every element is an edit")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1040))) (EApp (EVar "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTest false "inputs that share half their elements are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 1200)) true)) (DoLet false false (PVar "b") (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 2))) (ELit (LInt 1))))) (EVar "a")) (ERangeList (ELit (LInt 2001)) (ELit (LInt 2600)) true))) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the odd numbers are kept")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 600))) (EApp (EVar "keeps") (EVar "script")))) (ETuple (ELit (LString "the rest are edits")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1800))) (EApp (EVar "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTest false "a shared prefix, suffix, or both" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "prefix")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "Keep")) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true)) (EListLit (EApp (EVar "Delete") (ELit (LInt 100))) (EApp (EVar "Insert") (ELit (LInt 200)))))) (EApp (EApp (EVar "editScript") (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true) (EListLit (ELit (LInt 100))))) (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true) (EListLit (ELit (LInt 200))))))) (ETuple (ELit (LString "suffix")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EListLit (EApp (EVar "Delete") (ELit (LInt 100))) (EApp (EVar "Insert") (ELit (LInt 200)))) (EApp (EApp (EVar "map") (EVar "Keep")) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true)))) (EApp (EApp (EVar "editScript") (EBinOp "::" (ELit (LInt 100)) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))) (EBinOp "::" (ELit (LInt 200)) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))))) (ETuple (ELit (LString "both")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "Keep")) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EListLit (EApp (EVar "Delete") (ELit (LInt 100))) (EApp (EVar "Insert") (ELit (LInt 200))))) (EApp (EApp (EVar "map") (EVar "Keep")) (ERangeList (ELit (LInt 21)) (ELit (LInt 40)) true)))) (EApp (EApp (EVar "editScript") (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true) (EListLit (ELit (LInt 100)))) (ERangeList (ELit (LInt 21)) (ELit (LInt 40)) true))) (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true) (EListLit (ELit (LInt 200)))) (ERangeList (ELit (LInt 21)) (ELit (LInt 40)) true))))))))
(DTest false "one input is a prefix or a suffix of the other" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "prefix, second longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))) (EApp (EVar "Keep") (ELit (LInt 3))) (EApp (EVar "Insert") (ELit (LInt 4))) (EApp (EVar "Insert") (ELit (LInt 5))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (ETuple (ELit (LString "prefix, first longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))) (EApp (EVar "Delete") (ELit (LInt 3))) (EApp (EVar "Delete") (ELit (LInt 4))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "suffix, second longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Insert") (ELit (LInt 7))) (EApp (EVar "Insert") (ELit (LInt 8))) (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "suffix, first longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 7))) (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 7)) (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "the prefix and the suffix would overlap")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 1))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)))))) (ETuple (ELit (LString "the first is empty and the second is not")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Insert") (ELit (LInt 1))))) (EApp (EApp (EVar "editScript") (EListLit)) (EListLit (ELit (LInt 1)))))))))
(DProp false "a shared prefix and suffix are kept and the middles are compared" ((pp "p" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyApp (TyCon "List") (TyCon "Int"))) (pp "s" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "small") (EVar "p"))) (DoLet false false (PVar "suf") (EApp (EVar "small") (EVar "s"))) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "x"))) (EVar "suf"))) (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "y"))) (EVar "suf")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "oldSide") (EVar "script")) (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "x"))) (EVar "suf"))) (EBinOp "==" (EApp (EVar "newSide") (EVar "script")) (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "y"))) (EVar "suf")))) (EBinOp ">=" (EApp (EVar "keeps") (EVar "script")) (EBinOp "+" (EApp (EVar "length") (EVar "pre")) (EApp (EVar "length") (EVar "suf"))))) (EBinOp "==" (EApp (EVar "length") (EVar "script")) (EBinOp "-" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "length") (EVar "pre")) (EApp (EVar "length") (EVar "suf"))) (EApp (EVar "length") (EApp (EVar "small") (EVar "x")))) (EApp (EVar "length") (EApp (EVar "small") (EVar "y")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "small") (EVar "x"))) (EApp (EVar "small") (EVar "y")))))))))
(DTypeSig false "generalUnified" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "generalUnified" ((PVar "ctx") (PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "")) (EBlock (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EApp (EVar "splitLines") (EVar "a"))) (EApp (EVar "splitLines") (EVar "b")))) (DoLet false false (PVar "hs") (EApp (EApp (EVar "hunks") (EIf (EBinOp "<" (EVar "ctx") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "ctx"))) (EApp (EVar "runs") (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "script")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))) (DoExpr (EApp (EVar "concat") (EBinOp "::" (ELit (LString "--- A\n+++ B\n")) (EApp (EApp (EVar "map") (EVar "renderHunk")) (EVar "hs"))))))))
(DTypeSig false "textFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "textFrom" ((PVar "base") (PVar "xs")) (EApp (EVar "concat") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "base") (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 4))) (EBinOp "%" (EVar "x") (ELit (LInt 4))))))) (ELit (LString "\n"))))) (EApp (EApp (EVar "take") (ELit (LInt 9))) (EVar "xs")))))
(DTypeSig false "agreesWithGeneral" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "agreesWithGeneral" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 100))) (ETuple (ELit (LString "A")) (EVar "a"))) (ETuple (ELit (LString "B")) (EVar "b")))) (DoLet false false (PVar "general") (EApp (EApp (EApp (EVar "generalUnified") (ELit (LInt 100))) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "general"))) (EBinOp "==" (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "general")))) (EBinOp "||" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EApp (EVar "sideOf") (EListLit (ELit (LString " ")) (ELit (LString "-")))) (EVar "result")) (EApp (EVar "splitLines") (EVar "a"))))) (EBinOp "||" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EApp (EVar "sideOf") (EListLit (ELit (LString " ")) (ELit (LString "+")))) (EVar "result")) (EApp (EVar "splitLines") (EVar "b"))))))))
(DProp false "unified is as short as the general path and reproduces both texts, lines with no partner on both sides" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "agreesWithGeneral") (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "xs"))) (EApp (EApp (EVar "textFrom") (ELit (LInt 2))) (EVar "ys"))))
(DProp false "unified is as short as the general path and reproduces both texts, partly shared lines" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "agreesWithGeneral") (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "xs"))) (EApp (EApp (EVar "textFrom") (ELit (LInt 1))) (EVar "ys"))))
(DProp false "unified is as short as the general path and reproduces both texts, one alphabet" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "agreesWithGeneral") (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "xs"))) (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "ys"))))
(DTypeSig false "sideOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sideOf" ((PVar "signs") (PVar "result")) (EApp (EApp (EVar "flatMap") (EApp (EVar "stripSigns") (EVar "signs"))) (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "result")))))
(DTypeSig false "stripSigns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stripSigns" ((PList) PWild) (EListLit))
(DFunDef false "stripSigns" ((PCons (PVar "sign") (PVar "rest")) (PVar "line")) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "sign")) (EVar "line")) (arm (PCon "Some" (PVar "content")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "content"))) (ELit (LString "\n"))))) (arm (PCon "None") () (EApp (EApp (EVar "stripSigns") (EVar "rest")) (EVar "line")))))
(DTest false "lines with no partner at the start, the middle and the end" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "at the start"))) (ELit (LInt 3))) (ELit (LString "x\na\nb\n"))) (ELit (LString "a\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,2 @@\n-x\n a\n b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "at the start of the new side"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "y\na\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,3 @@\n+y\n a\n b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "in the middle"))) (ELit (LInt 3))) (ELit (LString "a\nx\nb\n"))) (ELit (LString "a\ny\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n-x\n+y\n b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "at the end"))) (ELit (LInt 3))) (ELit (LString "a\nb\nx\n"))) (ELit (LString "a\nb\ny\nz\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,4 @@\n a\n b\n-x\n+y\n+z\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "all three places"))) (ELit (LInt 1))) (ELit (LString "x\na\nx2\nb\nx3\n"))) (ELit (LString "a\ny\nb\ny2\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,4 @@\n-x\n a\n-x2\n+y\n b\n-x3\n+y2\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "the new side has two equal lines, the later is kept"))) (ELit (LInt 0))) (ELit (LString "0\n2\n"))) (ELit (LString "2\n2\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-0\n+2\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "the old side has two equal lines, the later is kept"))) (ELit (LInt 3))) (ELit (LString "3\n3\n"))) (ELit (LString "2\n3\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-3\n+2\n 3\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "insertions of a line and its partner before the match, as diff prints them"))) (ELit (LInt 2))) (ELit (LString "0\n1\n"))) (ELit (LString "1\n0\n0\n1\n2\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,5 @@\n+1\n+0\n 0\n 1\n+2\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "the match at the end of the new side, as diff prints it"))) (ELit (LInt 0))) (ELit (LString "2\n3\n0\n"))) (ELit (LString "3\n2\n2\n3\n"))) (ELit (LString "--- A\n+++ B\n@@ -0,0 +1,2 @@\n+3\n+2\n@@ -3 +4,0 @@\n-0\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "no line has a partner"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "c\nd\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-a\n-b\n+c\n+d\n"))))))
(DTypeSig false "bigText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigText" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "count")) (EApp (EVar "concat") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "bigLine") (EVar "tag")) (EVar "odd")) (EVar "tenth"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "count") (ELit (LInt 1))) true))))
(DTypeSig false "bigLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigLine" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "i")) (EIf (EBinOp "&&" (EVar "tenth") (EBinOp "==" (EBinOp "%" (EVar "i") (ELit (LInt 10))) (ELit (LInt 0)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n")))))
(DTypeSig false "signed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "signed" ((PVar "sign") (PVar "result")) (EApp (EApp (EVar "count") (EApp (EVar "isChange") (EVar "sign"))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "result"))))
(DTypeSig false "isChange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isChange" ((PVar "sign") (PVar "l")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "sign")) (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "---"))) (EVar "l")))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "+++"))) (EVar "l")))))
(DTest false "every line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "a"))) (EVar "False")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "b"))) (ELit (LString "b"))) (EVar "False")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
(DTest false "every tenth line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "x"))) (EVar "True")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "y"))) (EVar "True")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("diff") ((mem "Edit" true) (mem "editScript" false) (mem "unified" false) (mem "shortestWithin" false) (mem "splitLines" false) (mem "annotate" false) (mem "runs" false) (mem "hunks" false) (mem "renderHunk" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "drop" false))))
(DUse false (UseGroup ("string") ((mem "concat" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectEqual" false) (mem "expectEach" false) (mem "expectNotEqual" false))))
(DTypeSig false "row" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Expectation"))))))))
(DFunDef false "row" ((PVar "label") (PVar "ctx") (PVar "a") (PVar "b") (PVar "expected")) (ETuple (EVar "label") (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EApp (EApp (EVar "unified") (EVar "ctx")) (ETuple (ELit (LString "A")) (EVar "a"))) (ETuple (ELit (LString "B")) (EVar "b"))))))
(DTest false "empty, equal and disjoint inputs" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "both empty")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "editScript") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EListLit)))) (ETuple (ELit (LString "equal")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "only deletions")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit)))) (ETuple (ELit (LString "only insertions")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Insert") (ELit (LInt 1))) (EApp (EVar "Insert") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "disjoint: deletions first")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 3))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 3)))))))))
(DTest false "a change is its deletions, then its insertions" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "replace")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 9))) (EApp (EVar "Keep") (ELit (LInt 3))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 3)))))) (ETuple (ELit (LString "swap")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 1))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))) (ETuple (ELit (LString "block")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 0))) (EApp (EVar "Delete") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 2))) (EApp (EVar "Insert") (ELit (LInt 7))) (EApp (EVar "Insert") (ELit (LInt 8))) (EApp (EVar "Insert") (ELit (LInt 9))) (EApp (EVar "Keep") (ELit (LInt 5))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5)))) (EListLit (ELit (LInt 0)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 5)))))))))
(DTest false "the script is shortest on a known case" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EBinOp "-" (EApp (EMethodRef "length") (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)) (ELit (LInt 8))))) (ELit (LInt 3)))))
(DTest false "the measured cases, byte for byte as the diff tool prints them" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "empty to three lines"))) (ELit (LInt 3))) (ELit (LString ""))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "--- A\n+++ B\n@@ -0,0 +1,3 @@\n+a\n+b\n+c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "three lines to empty"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString ""))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +0,0 @@\n-a\n-b\n-c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "final newline dropped on the new side"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "a\nb\nc"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n+c\n\\ No newline at end of file\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "insertion at the start"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "x\na\nb\nc\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,4 @@\n+x\n a\n b\n c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "insertion at the end"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "a\nb\nc\ny\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,4 @@\n a\n b\n c\n+y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "swapped lines, deletion first"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "b\na\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-a\n b\n+a\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "equal texts"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "a\nb\n"))) (ELit (LString ""))))))
(DTest false "a missing final newline" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on the old side"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nc\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+c\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on the old side, last line changed"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nd\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+d\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on both sides, last line changed"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nd"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+d\n\\ No newline at end of file\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "on both sides, equal"))) (ELit (LInt 3))) (ELit (LString "a\nb\nc"))) (ELit (LString "a\nb\nc"))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line each, only the newline differs"))) (ELit (LInt 3))) (ELit (LString "a"))) (ELit (LString "a\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+a\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line each, different"))) (ELit (LInt 3))) (ELit (LString "a"))) (ELit (LString "b"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b\n\\ No newline at end of file\n"))))))
(DTest false "single lines and counts of one" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line replaced"))) (ELit (LInt 3))) (ELit (LString "a\n"))) (ELit (LString "b\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-a\n+b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line then two"))) (ELit (LInt 3))) (ELit (LString "a\n"))) (ELit (LString "a\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1,2 @@\n a\n+b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "empty to one unterminated line"))) (ELit (LInt 3))) (ELit (LString ""))) (ELit (LString "x"))) (ELit (LString "--- A\n+++ B\n@@ -0,0 +1 @@\n+x\n\\ No newline at end of file\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one unterminated line to empty"))) (ELit (LInt 3))) (ELit (LString "x"))) (ELit (LString ""))) (ELit (LString "--- A\n+++ B\n@@ -1 +0,0 @@\n-x\n\\ No newline at end of file\n"))))))
(DTest false "changes in the middle" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "one line in the middle"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "deletions then insertions"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\nA\nB\nC\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n-2\n-3\n-4\n+A\n+B\n+C\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "more deletions than insertions"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\nA\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,3 @@\n 1\n-2\n-3\n-4\n+A\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "pure insertions"))) (ELit (LInt 3))) (ELit (LString "1\n5\n"))) (ELit (LString "1\nA\nB\nC\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,5 @@\n 1\n+A\n+B\n+C\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "CR is content"))) (ELit (LInt 3))) (ELit (LString "a\r\nb\r\n"))) (ELit (LString "a\r\nc\r\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n a\r\n-b\r\n+c\r\n"))))))
(DTest false "two changes with a gap between them, context 0" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 0"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4,2 +4,2 @@\n-4\n-5\n+X\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 1"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -6 +6 @@\n-6\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 2"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -7 +7 @@\n-7\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 3"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -8 +8 @@\n-8\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 4"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -9 +9 @@\n-9\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 5"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -10 +10 @@\n-10\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 6"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -11 +11 @@\n-11\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 7"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -12 +12 @@\n-12\n+Y\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 8"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -4 +4 @@\n-4\n+X\n@@ -13 +13 @@\n-13\n+Y\n"))))))
(DTest false "two changes with a gap between them, context 1" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 0"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,4 +3,4 @@\n 3\n-4\n-5\n+X\n+Y\n 6\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 1"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,5 +3,5 @@\n 3\n-4\n+X\n 5\n-6\n+Y\n 7\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 2"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,6 +3,6 @@\n 3\n-4\n+X\n 5\n 6\n-7\n+Y\n 8\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 3"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -7,3 +7,3 @@\n 7\n-8\n+Y\n 9\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 4"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -8,3 +8,3 @@\n 8\n-9\n+Y\n 10\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 5"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -9,3 +9,3 @@\n 9\n-10\n+Y\n 11\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 6"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -10,3 +10,3 @@\n 10\n-11\n+Y\n 12\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 7"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -11,3 +11,3 @@\n 11\n-12\n+Y\n 13\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 8"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -3,3 +3,3 @@\n 3\n-4\n+X\n 5\n@@ -12,3 +12,3 @@\n 12\n-13\n+Y\n 14\n"))))))
(DTest false "two changes with a gap between them, context 3" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 0"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\nY\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,8 +1,8 @@\n 1\n 2\n 3\n-4\n-5\n+X\n+Y\n 6\n 7\n 8\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 1"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\nY\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,9 +1,9 @@\n 1\n 2\n 3\n-4\n+X\n 5\n-6\n+Y\n 7\n 8\n 9\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 2"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\nY\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,10 +1,10 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n-7\n+Y\n 8\n 9\n 10\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 3"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\nY\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,11 +1,11 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n-8\n+Y\n 9\n 10\n 11\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 4"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\nY\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,12 +1,12 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n-9\n+Y\n 10\n 11\n 12\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 5"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\nY\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,13 +1,13 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n 9\n-10\n+Y\n 11\n 12\n 13\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 6"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\nY\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,14 +1,14 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n 8\n 9\n 10\n-11\n+Y\n 12\n 13\n 14\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 7"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\nY\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n@@ -9,7 +9,7 @@\n 9\n 10\n 11\n-12\n+Y\n 13\n 14\n 15\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "gap 8"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "1\n2\n3\nX\n5\n6\n7\n8\n9\n10\n11\n12\nY\n14\n15\n16\n17\n18\n19\n20\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,7 +1,7 @@\n 1\n 2\n 3\n-4\n+X\n 5\n 6\n 7\n@@ -10,7 +10,7 @@\n 10\n 11\n 12\n-13\n+Y\n 14\n 15\n 16\n"))))))
(DTest false "context larger than the file" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 0"))) (ELit (LInt 0))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -3 +3 @@\n-3\n+X\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 1"))) (ELit (LInt 1))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -2,3 +2,3 @@\n 2\n-3\n+X\n 4\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 3"))) (ELit (LInt 3))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n 2\n-3\n+X\n 4\n 5\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "context 100"))) (ELit (LInt 100))) (ELit (LString "1\n2\n3\n4\n5\n"))) (ELit (LString "1\n2\nX\n4\n5\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,5 @@\n 1\n 2\n-3\n+X\n 4\n 5\n"))))))
(DTypeSig false "small" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "small" ((PVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 3))) (EBinOp "%" (EVar "x") (ELit (LInt 3)))))) (EApp (EApp (EVar "take") (ELit (LInt 7))) (EVar "xs"))))
(DTypeSig false "newSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "newSide" ((PVar "script")) (EApp (EApp (EDictApp "flatMap") (EVar "pickNew")) (EVar "script")))
(DTypeSig false "pickNew" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickNew" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Insert" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Delete" PWild)) (EListLit))
(DTypeSig false "oldSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "oldSide" ((PVar "script")) (EApp (EApp (EDictApp "flatMap") (EVar "pickOld")) (EVar "script")))
(DTypeSig false "pickOld" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickOld" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Delete" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Insert" PWild)) (EListLit))
(DTypeSig false "keeps" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyCon "Int")))
(DFunDef false "keeps" ((PVar "script")) (EApp (EMethodRef "length") (EApp (EApp (EDictApp "flatMap") (EVar "pickKeep")) (EVar "script"))))
(DTypeSig false "pickKeep" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickKeep" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickKeep" (PWild) (EListLit))
(DTypeSig false "lcsLength" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "lcsLength" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "lcsLength" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "lcsLength" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "lcsLength") (EVar "xs")) (EVar "ys"))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "max") (EApp (EApp (EVar "lcsLength") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "the new side of the script is the second list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "newSide") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EApp (EVar "small") (EVar "ys"))))
(DProp false "the old side of the script is the first list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "oldSide") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EApp (EVar "small") (EVar "xs"))))
(DProp false "the Keeps are a longest common subsequence" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "keeps") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))))
(DProp false "the script has no more edits than the shortest possible" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EApp (EVar "editScript") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys")))) (EBinOp "-" (EBinOp "+" (EApp (EMethodRef "length") (EApp (EVar "small") (EVar "xs"))) (EApp (EMethodRef "length") (EApp (EVar "small") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "small") (EVar "xs"))) (EApp (EVar "small") (EVar "ys"))))))
(DTypeSig false "textOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "textOf" ((PVar "xs")) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "\n"))))) (EApp (EVar "small") (EVar "xs")))))
(DProp false "unified is empty exactly when the texts are equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EApp (EApp (EVar "unified") (ELit (LInt 2))) (ETuple (ELit (LString "A")) (EApp (EVar "textOf") (EVar "xs")))) (ETuple (ELit (LString "B")) (EApp (EVar "textOf") (EVar "ys")))) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "small") (EVar "xs")) (EApp (EVar "small") (EVar "ys")))))
(DTest false "unified is empty for equal texts, including ones without a final newline" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "with")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "a\nb\n")))) (ETuple (ELit (LString "B")) (ELit (LString "a\nb\n")))))) (ETuple (ELit (LString "without")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "a\nb")))) (ETuple (ELit (LString "B")) (ELit (LString "a\nb")))))) (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "")))) (ETuple (ELit (LString "B")) (ELit (LString "")))))))))
(DTest false "texts that differ only in the final newline are not equal" (EApp (EApp (EVar "expectNotEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (ELit (LString "a")))) (ETuple (ELit (LString "B")) (ELit (LString "a\n"))))))
(DTypeSig false "medium" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "medium" ((PVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 3))) (EBinOp "%" (EVar "x") (ELit (LInt 3)))))) (EApp (EApp (EVar "take") (ELit (LInt 12))) (EVar "xs"))))
(DProp false "a bound of 1: the new side of the script is the second list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "newSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "ys"))))
(DProp false "a bound of 1: the old side of the script is the first list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "oldSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "xs"))))
(DProp false "a bound of 1: the Keeps are a longest common subsequence" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "keeps") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))))
(DProp false "a bound of 1: the script has no more edits than the shortest possible" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 1))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EBinOp "-" (EBinOp "+" (EApp (EMethodRef "length") (EApp (EVar "medium") (EVar "xs"))) (EApp (EMethodRef "length") (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys"))))))
(DProp false "a bound of 2: the new side of the script is the second list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "newSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "ys"))))
(DProp false "a bound of 2: the old side of the script is the first list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "oldSide") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EVar "medium") (EVar "xs"))))
(DProp false "a bound of 2: the Keeps are a longest common subsequence" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "keeps") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))))
(DProp false "a bound of 2: the script has no more edits than the shortest possible" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EApp (EApp (EVar "shortestWithin") (ELit (LInt 2))) (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys")))) (EBinOp "-" (EBinOp "+" (EApp (EMethodRef "length") (EApp (EVar "medium") (EVar "xs"))) (EApp (EMethodRef "length") (EApp (EVar "medium") (EVar "ys")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "medium") (EVar "xs"))) (EApp (EVar "medium") (EVar "ys"))))))
(DTest false "inputs far apart are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 520)) true)) (DoLet false false (PVar "b") (ERangeList (ELit (LInt 1001)) (ELit (LInt 1520)) true)) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "every element is an edit")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1040))) (EApp (EMethodRef "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTest false "inputs that share half their elements are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 1200)) true)) (DoLet false false (PVar "b") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 2))) (ELit (LInt 1))))) (EVar "a")) (ERangeList (ELit (LInt 2001)) (ELit (LInt 2600)) true))) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the odd numbers are kept")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 600))) (EApp (EVar "keeps") (EVar "script")))) (ETuple (ELit (LString "the rest are edits")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1800))) (EApp (EMethodRef "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTest false "a shared prefix, suffix, or both" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "prefix")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "Keep")) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true)) (EListLit (EApp (EVar "Delete") (ELit (LInt 100))) (EApp (EVar "Insert") (ELit (LInt 200)))))) (EApp (EApp (EVar "editScript") (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true) (EListLit (ELit (LInt 100))))) (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true) (EListLit (ELit (LInt 200))))))) (ETuple (ELit (LString "suffix")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EListLit (EApp (EVar "Delete") (ELit (LInt 100))) (EApp (EVar "Insert") (ELit (LInt 200)))) (EApp (EApp (EMethodRef "map") (EVar "Keep")) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true)))) (EApp (EApp (EVar "editScript") (EBinOp "::" (ELit (LInt 100)) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))) (EBinOp "::" (ELit (LInt 200)) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))))) (ETuple (ELit (LString "both")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "Keep")) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EListLit (EApp (EVar "Delete") (ELit (LInt 100))) (EApp (EVar "Insert") (ELit (LInt 200))))) (EApp (EApp (EMethodRef "map") (EVar "Keep")) (ERangeList (ELit (LInt 21)) (ELit (LInt 40)) true)))) (EApp (EApp (EVar "editScript") (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true) (EListLit (ELit (LInt 100)))) (ERangeList (ELit (LInt 21)) (ELit (LInt 40)) true))) (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true) (EListLit (ELit (LInt 200)))) (ERangeList (ELit (LInt 21)) (ELit (LInt 40)) true))))))))
(DTest false "one input is a prefix or a suffix of the other" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "prefix, second longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))) (EApp (EVar "Keep") (ELit (LInt 3))) (EApp (EVar "Insert") (ELit (LInt 4))) (EApp (EVar "Insert") (ELit (LInt 5))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (ETuple (ELit (LString "prefix, first longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))) (EApp (EVar "Delete") (ELit (LInt 3))) (EApp (EVar "Delete") (ELit (LInt 4))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "suffix, second longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Insert") (ELit (LInt 7))) (EApp (EVar "Insert") (ELit (LInt 8))) (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "suffix, first longer")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Delete") (ELit (LInt 7))) (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 2))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 7)) (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (ELit (LString "the prefix and the suffix would overlap")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Keep") (ELit (LInt 1))) (EApp (EVar "Delete") (ELit (LInt 1))))) (EApp (EApp (EVar "editScript") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)))))) (ETuple (ELit (LString "the first is empty and the second is not")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Insert") (ELit (LInt 1))))) (EApp (EApp (EVar "editScript") (EListLit)) (EListLit (ELit (LInt 1)))))))))
(DProp false "a shared prefix and suffix are kept and the middles are compared" ((pp "p" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyApp (TyCon "List") (TyCon "Int"))) (pp "s" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "small") (EVar "p"))) (DoLet false false (PVar "suf") (EApp (EVar "small") (EVar "s"))) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "x"))) (EVar "suf"))) (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "y"))) (EVar "suf")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "oldSide") (EVar "script")) (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "x"))) (EVar "suf"))) (EBinOp "==" (EApp (EVar "newSide") (EVar "script")) (EBinOp "++" (EBinOp "++" (EVar "pre") (EApp (EVar "small") (EVar "y"))) (EVar "suf")))) (EBinOp ">=" (EApp (EVar "keeps") (EVar "script")) (EBinOp "+" (EApp (EMethodRef "length") (EVar "pre")) (EApp (EMethodRef "length") (EVar "suf"))))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "script")) (EBinOp "-" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EMethodRef "length") (EVar "pre")) (EApp (EMethodRef "length") (EVar "suf"))) (EApp (EMethodRef "length") (EApp (EVar "small") (EVar "x")))) (EApp (EMethodRef "length") (EApp (EVar "small") (EVar "y")))) (EApp (EApp (EVar "lcsLength") (EApp (EVar "small") (EVar "x"))) (EApp (EVar "small") (EVar "y")))))))))
(DTypeSig false "generalUnified" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "generalUnified" ((PVar "ctx") (PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "")) (EBlock (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EApp (EVar "splitLines") (EVar "a"))) (EApp (EVar "splitLines") (EVar "b")))) (DoLet false false (PVar "hs") (EApp (EApp (EVar "hunks") (EIf (EBinOp "<" (EVar "ctx") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "ctx"))) (EApp (EVar "runs") (EApp (EApp (EApp (EApp (EVar "annotate") (EVar "script")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))) (DoExpr (EApp (EVar "concat") (EBinOp "::" (ELit (LString "--- A\n+++ B\n")) (EApp (EApp (EMethodRef "map") (EVar "renderHunk")) (EVar "hs"))))))))
(DTypeSig false "textFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "textFrom" ((PVar "base") (PVar "xs")) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "base") (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 4))) (EBinOp "%" (EVar "x") (ELit (LInt 4))))))) (ELit (LString "\n"))))) (EApp (EApp (EVar "take") (ELit (LInt 9))) (EVar "xs")))))
(DTypeSig false "agreesWithGeneral" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "agreesWithGeneral" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 100))) (ETuple (ELit (LString "A")) (EVar "a"))) (ETuple (ELit (LString "B")) (EVar "b")))) (DoLet false false (PVar "general") (EApp (EApp (EApp (EVar "generalUnified") (ELit (LInt 100))) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "general"))) (EBinOp "==" (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "general")))) (EBinOp "||" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EApp (EVar "sideOf") (EListLit (ELit (LString " ")) (ELit (LString "-")))) (EVar "result")) (EApp (EVar "splitLines") (EVar "a"))))) (EBinOp "||" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EApp (EVar "sideOf") (EListLit (ELit (LString " ")) (ELit (LString "+")))) (EVar "result")) (EApp (EVar "splitLines") (EVar "b"))))))))
(DProp false "unified is as short as the general path and reproduces both texts, lines with no partner on both sides" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "agreesWithGeneral") (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "xs"))) (EApp (EApp (EVar "textFrom") (ELit (LInt 2))) (EVar "ys"))))
(DProp false "unified is as short as the general path and reproduces both texts, partly shared lines" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "agreesWithGeneral") (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "xs"))) (EApp (EApp (EVar "textFrom") (ELit (LInt 1))) (EVar "ys"))))
(DProp false "unified is as short as the general path and reproduces both texts, one alphabet" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "agreesWithGeneral") (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "xs"))) (EApp (EApp (EVar "textFrom") (ELit (LInt 0))) (EVar "ys"))))
(DTypeSig false "sideOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sideOf" ((PVar "signs") (PVar "result")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "stripSigns") (EVar "signs"))) (EApp (EApp (EVar "drop") (ELit (LInt 3))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "result")))))
(DTypeSig false "stripSigns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stripSigns" ((PList) PWild) (EListLit))
(DFunDef false "stripSigns" ((PCons (PVar "sign") (PVar "rest")) (PVar "line")) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "sign")) (EVar "line")) (arm (PCon "Some" (PVar "content")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "content"))) (ELit (LString "\n"))))) (arm (PCon "None") () (EApp (EApp (EVar "stripSigns") (EVar "rest")) (EVar "line")))))
(DTest false "lines with no partner at the start, the middle and the end" (EApp (EVar "expectEach") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "at the start"))) (ELit (LInt 3))) (ELit (LString "x\na\nb\n"))) (ELit (LString "a\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,2 @@\n-x\n a\n b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "at the start of the new side"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "y\na\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,3 @@\n+y\n a\n b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "in the middle"))) (ELit (LInt 3))) (ELit (LString "a\nx\nb\n"))) (ELit (LString "a\ny\nb\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,3 @@\n a\n-x\n+y\n b\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "at the end"))) (ELit (LInt 3))) (ELit (LString "a\nb\nx\n"))) (ELit (LString "a\nb\ny\nz\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,3 +1,4 @@\n a\n b\n-x\n+y\n+z\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "all three places"))) (ELit (LInt 1))) (ELit (LString "x\na\nx2\nb\nx3\n"))) (ELit (LString "a\ny\nb\ny2\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,5 +1,4 @@\n-x\n a\n-x2\n+y\n b\n-x3\n+y2\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "the new side has two equal lines, the later is kept"))) (ELit (LInt 0))) (ELit (LString "0\n2\n"))) (ELit (LString "2\n2\n"))) (ELit (LString "--- A\n+++ B\n@@ -1 +1 @@\n-0\n+2\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "the old side has two equal lines, the later is kept"))) (ELit (LInt 3))) (ELit (LString "3\n3\n"))) (ELit (LString "2\n3\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-3\n+2\n 3\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "insertions of a line and its partner before the match, as diff prints them"))) (ELit (LInt 2))) (ELit (LString "0\n1\n"))) (ELit (LString "1\n0\n0\n1\n2\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,5 @@\n+1\n+0\n 0\n 1\n+2\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "the match at the end of the new side, as diff prints it"))) (ELit (LInt 0))) (ELit (LString "2\n3\n0\n"))) (ELit (LString "3\n2\n2\n3\n"))) (ELit (LString "--- A\n+++ B\n@@ -0,0 +1,2 @@\n+3\n+2\n@@ -3 +4,0 @@\n-0\n"))) (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LString "no line has a partner"))) (ELit (LInt 3))) (ELit (LString "a\nb\n"))) (ELit (LString "c\nd\n"))) (ELit (LString "--- A\n+++ B\n@@ -1,2 +1,2 @@\n-a\n-b\n+c\n+d\n"))))))
(DTypeSig false "bigText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigText" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "count")) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "bigLine") (EVar "tag")) (EVar "odd")) (EVar "tenth"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EDictApp "count") (ELit (LInt 1))) true))))
(DTypeSig false "bigLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigLine" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "i")) (EIf (EBinOp "&&" (EVar "tenth") (EBinOp "==" (EBinOp "%" (EVar "i") (ELit (LInt 10))) (ELit (LInt 0)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n")))))
(DTypeSig false "signed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "signed" ((PVar "sign") (PVar "result")) (EApp (EApp (EDictApp "count") (EApp (EVar "isChange") (EVar "sign"))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "result"))))
(DTypeSig false "isChange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isChange" ((PVar "sign") (PVar "l")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "sign")) (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "---"))) (EVar "l")))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "+++"))) (EVar "l")))))
(DTest false "every line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "a"))) (EVar "False")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "b"))) (ELit (LString "b"))) (EVar "False")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
(DTest false "every tenth line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "x"))) (EVar "True")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "y"))) (EVar "True")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
