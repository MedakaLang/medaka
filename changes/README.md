# Changelog entries

Each change a Medaka user can notice gets its own file here, and a release
gathers them into [CHANGELOG.md](../CHANGELOG.md). A file each, so two pull
requests never edit the same lines.

## Writing one

Name the file `<slug-or-PR-number>.<kind>.md`, for example `6301.fixed.md` or
`string-padding.added.md`. A name that starts with the pull request's number
links to it in the release notes, so start a slug with a digit only for that.

| kind | for |
|---|---|
| `breaking` | a program that worked can now fail or behave differently; say what to write instead |
| `added` | something new: a language feature, a library function, a command or flag |
| `changed` | something that already existed works differently, and no program breaks |
| `fixed` | a bug a user could hit |
| `security` | a hole in what Medaka promises to stop |

Write one to a few plain sentences for someone who writes Medaka programs, not
for someone who works on the compiler. Say what they will see. A good one, as
`6301.breaking.md`:

```
`string.lines` no longer keeps a trailing `\r`. If you relied on it, split
with `split "\n"` instead.
```

## When none is needed

Nothing a user could notice: a refactor, a test, CI, a comment, internal
tooling. Markdown files are never counted. A pull request that touches `compiler/`, `stdlib/`, `runtime/` or
`editors/` then says so in a commit message, with a reason:

```
Changelog: none (internal refactor)
```

`sh test/changelog_check.sh` is the check CI runs. It reads committed changes.
