# shell-commit — findings (sprint sqlite-one-shell)

## F1 — an effect row that names a path forces the derived name to be rebuilt in every function

- **Category:** ergonomics
- **Severity:** workaround-required
- **Repro:**
  ```medaka
  stagedName : (path : String @FileWrite*) -> String
  stagedName path = "\{path}.medaka-staged"
  -- removeFile (stagedName path)  -- refused: the row reaches a name that is not an extension of `path`
  ```
- **Expected:** a helper that appends to the named argument keeps the argument's authority.
- **Actual:** the checker accepts only a derived name built by appending in the function that performs the effect, so `"\{path}.medaka-staged"` is written in five functions of `dbfile`.
- **Workaround:** repeat the `let staged = ...` in each function.
- **Notes:** the row's authority follows the expression, not the type of the helper's result.

## F2 — `canonicalizePath` answers its input when it fails, so a comparison of two results proves nothing

- **Category:** surprising-semantics
- **Severity:** workaround-required
- **Repro:** a relative path under a directory the caller cannot search, or a working directory longer than PATH_MAX: `canonicalizePath p == canonicalizePath p` for every `p`, and a link test written as `canonicalizePath staged == canonicalizePath path ++ suffix` passes for a symbolic link.
- **Expected:** an `Err`, or an absolute path.
- **Actual:** the input, unchanged (`stdlib/runtime.mdk`).
- **Workaround:** `dbfile` refuses a result that is not absolute.

## F3 — no extern answers "may I write this file" or "is this a link"

- **Category:** missing-stdlib
- **Severity:** workaround-required
- **Repro:** none; `stdlib/runtime.mdk` has no `access`, `lstat` or `readlink`.
- **Workaround:** opening the file for append (`appendFile path ""`) is the writability test (it writes nothing); a link is detected by comparing canonical paths.
- **Notes:** a rename-based commit needs both; a stdlib `lstat` and `access` would replace two workarounds.

## F4 — a tuple has no field access

- **Category:** ergonomics
- **Severity:** annoyance
- **Repro:** `map (st => st.3) (statFile path)` is `unexpected `.`; expected `)``.
- **Workaround:** a one-line pattern-matching helper (`statMtime (_, _, _, m) = m`).

## F5 — the stdlib lacks the primitives a safe rename commit needs (recorded from the sprint's two reviews)

- **Category:** missing-stdlib
- **Severity:** workaround-required
- **What is missing:** `lstat` (is this path a link, which inode), `access`/`faccessat` for the EFFECTIVE user, `flock` or an exclusive create (`O_EXCL`), a unique temporary name (`mkstemp`), and `fchown`/`fchmod` on the staged file.
- **What each would close:** `lstat` makes the link test exact (today: canonical-path comparison, which fails for a real name longer than PATH_MAX); an exclusive create plus a unique name closes the two-writer tear (today: one shared staging name, `<path>.medaka-staged`, each writer deletes the other's as a leftover); `faccessat` fixes setuid installs; `fchown` keeps the owner and group of a shared database.
- **Workaround:** `dbfile` refuses what it can check (permission via an append-open, regular file, a result that is not absolute) and documents the rest in its header and in design §10. Sprint-2 reviews: `/var/tmp/medaka-sprints/sqlite-one-shell/reports/REVIEW.md`, `REREAD-DBFILE.md` (D1 to D10).
- **Notes:** a request for these externs belongs to the stdlib owner; this sprint's surface rule forbids adding them.

