---
name: medaka-script
description: Write a throwaway script in Medaka instead of a Python or shell heredoc - a census over files, an edit across many files, a report from JSON or `git`. Load before writing any one-off script in this repository: a hook refuses throwaway Python that does not say what Medaka cannot do.
---

# A throwaway script in Medaka

An edit of files, four in five of the scripts agents write here, is one call from the
checkout's root:

```sh
./medaka run - <<'EOF'
import fs.{editFile}
import string.{replaceEach}

main = resultOrPanic "edit" (editFile "compiler/tools/fmt.mdk" (replaceEach [
  (r#"old text"#, r#"new text"#),
  (r#"second old text"#, r#"second new text"#),
]))
EOF
```

Each old text must be there exactly once, or nothing is written and the error says
where it nearly is. § "A script that edits files" has the other forms.

A script that counts, searches or reports is a `.mdk` file in the scratchpad, run by
the checkout's own `./medaka`:

```sh
./medaka run --policy scripts/agent/read.toml <abs path>.mdk [arguments]
```

`scripts/agent/read.toml` lets the script read any file, print, and start `git`. It
grants no `FileWrite` and no `Net`: a script that would write a file or reach the
network is refused before its first step, with the line to add. On Linux the kernel
holds `git` to the same, so `git log` and `git diff` work and `git commit` does not.

Written as above, from the checkout's root and with the policy's relative path, the
command is on the allowlist of `.claude/settings.json` and runs without a prompt. A
run under any other policy is asked about as any command is, and so is one with
`--no-confine` or `--allow-internal`: without the kernel, `git` is held by nothing.

Start from `scripts/agent/template.mdk`, which runs under that policy: it walks a
directory, reads lines, matches a regular expression, tallies in a `Map`, asks `git`,
and exits non-zero on failure.

## A script that edits files

The script is: read a file, check that an old text is there once, replace it, write
the file back. In Medaka the check is the function, and a failed edit writes nothing.
With several files, all are written or none:

```medaka
import fs.{editFiles}
import string.{insertAfter, replaceEach}

main =
  resultOrPanic
    "edit"
    (editFiles [
      (
        "src/loader.mdk",
        replaceEach [
          ("walkUp dir = ", "walkUp root dir = "),
          (
            r#"  let found = probe dir
  found
"#,
            r#"  probe root dir
"#,
          ),
        ],
      ),
      ("src/notes.txt", insertAfter "## Walk-up\n" "\nStops at `root`.\n"),
    ])
```

Feed it on standard input as at the top, or, where a heredoc is refused (an isolated
worktree) or the script is kept to run again, write it to the scratchpad and run
`./medaka run <abs path>.mdk`. Neither takes a policy: a run without one may read and
write files, and may not start a program. It is not on the allowlist.

A hook (`.claude/hooks/script-reminder.py`) refuses throwaway Python: `python3 -c`, a
Python heredoc, a program piped to `python3`, a `.py` file written to or run from a
scratch directory. A script kept in the checkout and `python3 -m` pass. See § "When it
has to be Python" for the one way through.

| For | Use |
|---|---|
| one text, there once | `replaceOnce old new` |
| several, each there once, in order | `replaceEach [(old, new), ...]` |
| a text there `n` times, all replaced | `replaceExactly n old new`; `replaceExactly 0` asserts it is absent |
| a word, and no longer word that holds it | `replaceWordExactly n old new` |
| lines 10 to 14, when line 10 is the text expected | `replaceLines 10 14 "text of line 10" new`; `""` deletes them |
| text put beside an anchor that is there once | `insertAfter anchor new`, `insertBefore anchor new` |
| a block between two markers | `cutBetween start end`, then join the parts |
| one file | `fs.editFile path f` |
| several files, all written or none | `fs.editFiles [(path, f), ...]` |
| an edited copy at another path | `fs.copyFile from to`, then `editFile to f` |
| two steps on one text | a `do` block: `s => do`, `a <- replaceOnce ... s`, `replaceOnce ... a` |

A whole declaration is edited by its name, not by its text, so `fmt` may have laid it
out in any way. Its signature, clauses, attributes and the comment above it are taken
together; a name the file does not declare writes nothing:

```sh
./medaka codemod delete-decl --name walkUp,probe --write <abs path>.mdk
./medaka codemod replace-decl --name walkUp --text "$(cat new.mdk)" --write <abs path>.mdk
```

Without `--write` they only say which files would change. Then run `medaka_check`, which
names each use of what was deleted. A name is changed everywhere by `medaka_rename`.

A failed edit says where the old text nearly is: the lines of each occurrence when
there are several, and when there is none the line where its first lines are and the
first line that differs. Read that before reading the file again.

After an edit under `compiler/` or `stdlib/`, each run prints one more line on standard
error, `warning: this ./medaka was built from …`. An edit script's result does not depend
on it, so go on, and rebuild before a run whose answer you judge. Do not send standard
error to `/dev/null`: a failed edit says why there.

Quote text taken from a file as `r#"..."#`. Everything between `r#"` and `"#` is the
text: nothing is an escape, every space and line break is kept, and quotes of any
number may be in it or end it. Two things to know:

- Do not put the three quotes of a block inside the hashes: `r#"""x"""#` is the text
  `""x""`, not `x`.
- A text that itself holds `"#` takes two hashes, `r##"..."##`: an edit of Medaka
  source, or of a page that quotes it. With one hash the literal ends early; the
  error `L-RAW-ENDS-EARLY` points at that end and names the line of the `"#` left over.

`r"..."` is the short form for one line with no quote in it, a regular expression for
one. In a plain string `\{` starts an interpolation, so a literal `\{` there is `\\{`.

## When the script needs more

Copy `scripts/agent/read.toml` to the scratchpad, add the lines the refusal names
(`FileWrite = ["out/*"]`, `Exec = ["git", "gh"]`, `Net = true`), and run under the
copy. A policy that grants `FileWrite` over the script, the policy or `./medaka`
prints a warning for each: keep written paths apart from them.

Stay with shell for one command, and for a pipeline of two or three.

## When it has to be Python

Python is for what Medaka cannot do: a library with no Medaka module (YAML, pickle, a
plot), a test of Python code itself (this repository's hooks and `scripts/*.py`), a
format only a Python tool reads. Put the reason in the script, on a line of its own or
after the command, in three words or more:

```sh
python3 - <<'EOF'
# python-because: reads the pickle of perf stacks
...
EOF
```

The hook lets that through, and `python3 scripts/agent_usage.py` prints every reason
given. Each is a gap in Medaka to close, so name what is missing, not that Python was
nearer to hand. A script that edits files, counts, searches, reads JSON, TOML or CSV, or
calls `git` has no such reason. In a checkout with no `./medaka` the hook lets Python
run and says to build one.

## What goes wrong on the first try

| You wrote | Write |
|---|---|
| `a != b` | `a /= b`. `not x` negates; a leading `!` reads a `Ref`. |
| `acc ++ [x]` in a loop | `x :: acc`, then `reverse` from `list`; or `map`, `filter`, `fold`. Appending is quadratic: 20,000 appends take 3 s. |
| `length text` | `import string as Str`, then `Str.length text`. `length` counts a list. |
| `lines text` for a file's lines | `fs.readLines path`, or `splitLines text` from `string`. `lines "a\nb\n"` is `["a", "b", ""]`. |
| `head`, `take`, `reverse`, `sortBy` bare | `import list.{head, take}`. The error for an unbound name gives the import. |
| a signature with the effects guessed | No signature; `./medaka check <file>` prints the one each function has. |
| `P.run "/usr/bin/git"`, or `fs.findProgram` first | `P.run "git" options`. The policy can then name the program: `Exec = ["git"]`. |
| `runOptions` for a command that reads the repo | `P.inheritOptions ()`, which keeps the current directory and environment. `runOptions` starts in `/` with neither. |
| `./medaka run - <<'EOF'` in a loop | A file. A program on standard input is compiled every run (150 ms); a file's second run takes 20 to 60 ms. |
| a result dropped on a line of its own | `match` it, or `resultOrPanic "what" (...)`. A `Result` is a value. |

`runCommand "git" ["status"]` answers `Ok (exitCode, stdout, stderr)` and is enough
when the command needs no options. `exit 2` ends the run with that code, and
`eprintln` from `io` writes to standard error.

## Finding a function

- [`docs/stdlib/all-names.md`](../../../docs/stdlib/all-names.md): every exported name, by
  module. `fs` (walk, glob, read, write, rename), `regex`, `json` (and `json.decoder`, which reads a document into records), `toml`, `csv`,
  `map`, `set`, `string`, `path`, `process`, `args`, `diff`, `time`.
- [`docs/guide/11-writing-scripts.md`](../../../docs/guide/11-writing-scripts.md):
  worked scripts (edit a file, count a repository, run a command with a time limit,
  JSON to a report).
- [`docs/guide/from-python.md`](../../../docs/guide/from-python.md): § "Python and shell
  idioms in Medaka", a table from each idiom to its Medaka form.

## Speed

Measured 2026-12-25 against `python3`, same output: a 180 KB edit takes 35 ms (Python
17 ms), three regular expressions over 2 MB take 400 ms (Python 150 ms), and a loop of
integer arithmetic runs in 0.8 of Python's time. Each import adds to the first run
of a file (a script with four imports: 180 ms first, 60 ms after). For an input of
hundreds of megabytes, `./medaka build <file> -o <binary>`.
