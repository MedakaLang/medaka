# File links: a stated permission

**Status:** decided by Val on 2026-12-19 and built. Steps 1 and 2 below are in
the tree; step 3 is recorded as a later option and is not built. Epic #5690
(EPIC: checkable agents), milestone C1; found by the adversarial hunt of #5684.

## 1. The problem

A file bound is resolved once, when its function is entered
(`docs/spec/EFFECTS-SEMANTICS.md` §2.3). With that, every file a run reaches
lies within what its manifest named when the program started. Three limits
were left, all stated in the threat model:

| Limit | What it lets a program do | Does it break the manifest? |
|---|---|---|
| A function called again | exceed that function's own bound on a later call | no: `main`'s bound was fixed at start |
| Check-then-use race (#3585) | swap a link between the check and the system call | yes, when it wins the race |
| Rename inside a write bound | move a file under a name it may read | no link is involved |

## 2. The finding

The first two limits need one thing: the program changes what a link points
at, or puts a link where there was none. Following a link is not the danger. A
followed link is always checked against the bound as it was entered, so it can
only land inside the bound.

So the cut that matters is which programs can make or move a link, and not
which functions follow one. A program that can do neither has only the host's
links to work with, and the host is trusted.

That changes the cost. Refusing to follow links breaks macOS `/tmp`,
`/etc/resolv.conf`, pnpm, Nix, virtualenvs and Kubernetes secret mounts.
Refusing to make or move them breaks none of those.

## 3. What was decided

### Step 1. Making a link is an effect

A built-in label, `FileLink`. `createSymlink` performs it:

```
extern createSymlink : (target : String) -> (path : String) -> <FileWrite path, FileLink> Result String Unit
```

It is an ordinary atomic host label. The checker, inference, manifests,
policies and `check-policy` handle it with no new machinery, and it is part of
the `IO` join. A program whose manifest has no `FileLink` contains no call that
makes a link, and a policy can refuse it. There is no run-time part.

The name was chosen over `Links` and `Symlink` because the built-in labels read
as actions (`FileRead`, `FileWrite`), and over `FileRedirect` for length. A
manifest prints its keys in order, so it sits beside the other two file labels.

### Step 2. Moving a link is the same effect

`rename` moves whatever entry it is given, so it could move a link the host
made. It now refuses a source that is a link (`ENOTCAPABLE`), and a second
extern moves one and performs the label:

```
extern renameLink : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result String Unit
```

`renameLink` refuses a source that is not a link (`EINVAL`), so the two
partition the entries between them. It is one extra function and not a second
family: every other file function is unchanged. `rename` onto a name that
holds a link still works, since that removes a link and moves none. A separate
extern is needed, and not a helper over `readLink` and `createSymlink`, because
the usual way to re-point a link atomically is to make a temporary one and
rename it over the old.

After steps 1 and 2 a program with no `FileLink` in its manifest makes no link
and moves none. The check is static and lexical: a function's row says what
that function does, and no engine keeps any state for it.

The wasm host's `rename` refuses a link in the same way and it has no
`renameLink`, so a wasm program moves no link. That is a recorded gap
(`compiler/backend/extern_catalog.mdk`).

### Step 3, not built. Not following a link inside a bound

One route survives steps 1 and 2. A relative link reads its text against the
directory that holds it, so renaming that directory changes what a host-made
relative link names, and plain `rename` does that. The manifest still holds
(`main`'s bound refuses the path); what moves is a function's own bound on a
later call.

Closing it means a bounded operation refuses to pass through any link inside
the bound's directory. It can ride the row with no second function family:

- A bound pushes a frame at run time already. The frame would record whether
  its row carries `FileLink`.
- An operation would refuse links inside a bound's directory when some
  enclosing bound of its kind lacks the label.
- Links in the bound's own text would still be followed, once, when the bound
  is entered. That is what keeps `"/tmp/work/*"` working on macOS: the host
  vouches for the text of the manifest, and nothing beneath it is followed.
- The whole domain confines nothing, so a program with plain `FileRead` is
  unaffected.

It was left out for its cost:

- It is a mode and not an effect. An unannotated helper would follow links or
  not according to who called it, so its inferred row would not say which.
- Each engine needs its own path walker in place of `realpath` (the C runtime,
  the tree evaluator, the wasm host).
- Host links inside a bound would stop working without the label: pnpm's
  `node_modules`, a virtualenv's `bin/python`, a Kubernetes secret mount.

## 4. What each step closes

| | Bound fixed at entry | Steps 1 + 2 | Step 3 |
|---|---|---|---|
| Manifest holds, no race | yes | yes | yes |
| Function's own bound on a later call | open | open only by renaming a directory that holds a host-made relative link | closed |
| Race (#3585) run by the program itself | open | the same narrow route | closed with directory handles |
| Race run by another process | open | open | closed with directory handles |
| Rename inside a write bound | open | open | open |
| Host links (`/tmp`, pnpm, Nix) | work | work | need `FileLink`, except in a bound's own text |

"Rename inside a write bound" is not a link problem and no step touches it. It
belongs with a read bound that overlaps a write bound.

## 5. Other ways to make a link

- `Exec`: a child process has the user's whole authority already. Out of
  scope, as the threat model says.
- `FFI`: the same.
- Hard links: no extern makes one. One that is added performs `FileLink`.
- An archive extractor written in Medaka makes links through `createSymlink`,
  so it needs `FileLink`.

## 6. What changed for existing programs

- A declared row on a function that calls `createSymlink` needs `FileLink`.
  An inferred row gains it by itself.
- A policy that granted every host label one by one, to admit a program whose
  manifest says `IO`, needs `FileLink = true`: `IO` is now the join of twelve
  labels.
- `rename` on a symbolic link is an `Err`; the call becomes `renameLink`.

## 7. Landing

The seed compiler must know a label before the stdlib can use it, and must
have a catalog row for an extern before `stdlib/runtime.mdk` can declare it.
So the change was built in two phases with a seed refresh after each: the
label and the catalog and emitter rows first, then the declarations.
