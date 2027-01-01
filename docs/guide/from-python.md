# Coming from Python

This Python script counts the lines of a log by level:

```
from collections import Counter

counts = Counter(line.split(" ")[0] for line in open("app.log"))
for name, n in sorted(counts.items()):
    print(f"{name}: {n}")
```

And this is the same script in Medaka. Its first statement writes a log to read, so that
you can run it as it stands.

```medaka
import fs.{readLines}
import map.{countOn, entries}
import string.{takeWhile}

level : String -> String
level line = takeWhile (/= ' ') line

main =
  resultOrPanic
    "write"
    (writeFile "app.log" "WARN disk full\nINFO started\nWARN disk full\n")
  match readLines "app.log"
    Err e => println "cannot read the log: \{e}"
    Ok lines =>
      each
        ((name, n) => println "\{name}: \{n}")
        (entries (countOn level lines))
```

```medaka-expect
INFO: 1
WARN: 2
```

You will meet these differences first:

- Arguments are separated by spaces. `takeWhile (/= ' ') line` passes two of them, and the
  parentheses are there for grouping.
- There is no `for`. `each f xs` runs a function on every element, and `map`, `filter` and
  `fold` build a new value. `countOn` does the job of `Counter` and returns a
  `Map`. For a variable that changes, use a [`Ref`](02-expressions.md#mutable-state-goes-in-a-ref).
- A missing file does not raise. `readLines` returns `Err e` or `Ok lines`, and you match
  on that to get at the lines. Where Python code would let the exception end the script,
  write `resultOrPanic "reading the log" (readLines "app.log")`.
- A condition is a `Bool`. For `if xs:` write `if not (isEmpty xs)`, and for `if x is None`
  match on an `Option`.
- An `Int` has 63 bits and stops the program when it overflows. `/` on two `Int`s discards
  the fraction, and for negative numbers it rounds the other way from `//`
  ([Floats and integers](11-writing-scripts.md#floats-and-integers)).
- Functions have no keyword arguments and no defaults. A function with many settings takes
  a record.

[Writing a script in Medaka](11-writing-scripts.md) has longer programs: editing files,
counting what is in a repository, running commands, and turning JSON into a report.

## Python and shell idioms in Medaka

Each row is an idiom from Python, the shell or both, and the Medaka line that does the same.
The table was made from a collection of scripts. The middle column counts the scripts that
used the idiom, and the rows are in that order, except that the ones with a dash were added
later. File times, in the last row, are seconds since the Unix epoch and may have a
fraction.

The lines on the right are taken from two programs in the test suite. Most of them belong to
the first program below. Those that use `sh` or `runCommand` belong to the second, which
starts other programs and so needs a policy that allows it:

```toml
[agent.capabilities]
Stdout = true
Exec = ["echo", "sh"]
FileRead = true
FileWrite = true
```

```medaka-nocheck: setup only; the table that follows holds the cells that complete this program
import diff.{unified}
import fs.{copyFile, makeDirAll, readLines}
import env
import json.{atPath, parse}
import list.{last, reverse, sort, sortOn, take}
import map.{countOn, entries}
import path.{basename}
import regex as R
import string.{contains, replaceAll, split, trim}
import float.{toFixed, toSignificant}

matchText : R.Match -> String
matchText m = m.text

main =
  let s = "  abba 7, banana 12  "
  let xs = ["ccc", "a", "bb", "a"]
  let nums = [1, 2, 3, 4]
  let x = 3.14159265
  let digits = R.compileOrPanic r"\d+"
  let doc = "{\"a\": {\"b\": 1}}"
  let (p, t) = ("logs/out.txt", "hello\n")
  let (file, f) = ("notes.txt", "old.txt")
  let (a, textA) = ("a.txt", "one\ntwo\n")
  let (b, textB) = ("b.txt", "one\n2\n")
  let (target, link) = ("notes.txt", "latest.txt")
  let mtime = 1700000000.5
  resultOrPanic "setup" (makeDirAll "logs")
  resultOrPanic "setup" (writeFile file "alpha beta\nbeta gamma\ngamma\n")
  resultOrPanic "setup" (writeFile f "")
  resultOrPanic "setup" (writeFile a textA)
  -- cells
```

```medaka-nocheck: setup only; the table that follows holds the cells that complete this program
import fs.{makeDirAll}
import string.{trim}

main =
  let sh script = runCommand "sh" ["-c", script]
  let stdout (_, out, _) = out
  let merged (_, out, err) = out ++ err
  let cmd = "echo out; echo err >&2; exit 2"
  resultOrPanic "setup" (makeDirAll "d")
  -- cells
```

| Python or shell | scripts | Medaka |
|---|---:|---|
| `os.environ.get("K", "d")`, `${K:-d}` | 7,176 | `println (Env.getOr "K" "d")` |
| `print(f"total: {1 + 2}")`, `echo "total: $((1 + 2))"` | 6,557 | `println "total: \{1 + 2}"` |
| `open(p, "w").write(t)`, `echo t > p` | 6,176 | `resultOrPanic "write" (writeFile p t)` |
| `s.replace("a", "o")` | 6,165 | `println (replaceAll "a" "o" s)` |
| `s.strip()` | 6,165 | `println (debug (trim s))` |
| `s.split(",")` | 6,165 | `println (debug (split "," s))` |
| `open(p).read()`, `cat p` | 6,105 | `println (debug (readFile p))` |
| `a \| b` | 5,872 | `println (debug (xs \|> sort \|> reverse))` |
| `cmd 2>&1`, `subprocess.run(..., stderr=STDOUT)` | 4,974 | `println (debug (map merged (sh cmd)))` |
| `cd d && cmd` | 4,315 | `println (debug (map stdout (sh "cd d && \{cmd}")))` |
| `$?`, `proc.returncode` | 4,292 | `println (debug (sh cmd))` |
| `for x in xs:` | 3,749 | `each println xs` |
| `$(echo hi)`, `subprocess.check_output(["echo", "hi"])` | 3,079 | `println (debug (map (trim << stdout) (runCommand "echo" ["hi"])))` |
| `grep beta file` | 2,651 | `println (debug (map (filter (contains "beta")) (readLines file)))` |
| `tail -n 1 file` | 2,179 | `println (debug (map last (readLines file)))` |
| `head -n 2 file` | 1,807 | `println (debug (map (take 2) (readLines file)))` |
| `mkdir -p a/b/c`, `os.makedirs(p, exist_ok=True)` | 1,555 | `resultOrPanic "mkdir" (makeDirAll "a/b/c")` |
| `sys.argv[1:]`, `"$@"` | 1,328 | `println (debug (args ()))` |
| `sed 's/b+/B/g'`, `re.sub(r"b+", "B", s)` | 1,255 | `println (R.replaceAll (R.compileOrPanic r"b+") "B" s)` |
| `[n * n for n in nums if n % 2 == 0]` | 1,253 | `println (debug (map (n => n * n) (filter isEven nums)))` |
| `rm f`, `os.remove(f)` | 1,249 | `resultOrPanic "rm" (removeFile f)` |
| `re.findall(r"\d+", s)` | 1,051 | `println (debug (map matchText (R.findAll digits s)))` |
| `printf "%.2f"`, `f"{x:.2f}"` | 882 | `println (toFixed 2 x)` |
| `'%.6g' % x`, `f"{x:.6g}"` | – | `println (toSignificant 6 x)` |
| `sorted(xs, key=len)` | 789 | `println (debug (sortOn stringLength xs))` |
| `wc -l file` | 777 | `println (debug (map length (readLines file)))` |
| `cp a b`, `shutil.copy(a, b)` | 712 | `resultOrPanic "cp" (copyFile a b)` |
| `json.loads(doc)["a"]["b"]` | 679 | `println (debug (flatMap (atPath ["a", "b"]) (parse doc)))` |
| `basename p`, `os.path.basename(p)` | 552 | `println (basename p)` |
| `sort \| uniq -c`, `Counter(xs)` | 507 | `println (debug (entries (countOn (x => x) xs)))` |
| `diff -u a b`, `difflib.unified_diff` | 336 | `print (unified 3 (a, textA) (b, textB))` |
| `os.symlink(target, link)`, `ln -s target link` | – | `resultOrPanic "ln" (createSymlink target link)` |
| `os.utime(p, (mtime, mtime))`, `touch -d @mtime p` | – | `resultOrPanic "touch" (setModifiedTime p mtime)` |

Where a count is shared (the three string idioms), the three were counted together.
Cells that print nothing, such as the `makeDirAll` one, are run for what they change on disk.
