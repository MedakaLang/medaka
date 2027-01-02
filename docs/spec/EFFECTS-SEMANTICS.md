# Effect-and-Capability Semantics for Medaka

**Status:** specification (theory-first, *idealized*). **Scope:** the typing,
inference, and meaning of Medaka's effect rows — including **parameterized
effects** (effect labels refined by a domain-drawn parameter) — and the
conditions under which the effect discipline is *sound*, the inference *principal*,
and the resulting row a trustworthy **capability manifest**.

## 0. Purpose and the non-derivation principle

Medaka annotates function types with **effect rows** (`<IO>`, `<Net "a.com/*">`,
`<Rand, Clock>`, `<IO | e>`). The intent is bigger than "track side effects": a
sound, fine-grained row is a **compiler-verified capability manifest** — the type
tells you (and the platform that runs the module) exactly what authority the code
exercises. The hard part is **parameterized effects**: a label like `Net` carries
a *parameter* (which hosts? which paths?) drawn from a refinement domain, and the
parameter must be tracked soundly through inference so that a module pinned to
`<Net "idp.example.com/*">` provably cannot reach `evil.com`.

This document fixes the semantics **from the theory of type-and-effect systems
and capability safety**, not from the current code. It is written to be a *target
the implementation is audited against* — deliberately *idealized*: where the
theory points past what is built (e.g. richer parameter domains, more precise
abstraction, interprocedural authority tracking), the spec follows the theory and
the gap becomes an audit finding, not a constraint on the spec. Where spec and
implementation disagree, that disagreement is a finding to triage; the spec is
**not** a description of present behavior.

Theory anchors:

- **The type-and-effect discipline** — Gifford & Lucassen (FX, 1986/88);
  Talpin & Jouvelot (*The Type and Effect Discipline*, 1994). A typing judgment
  carries a third component, the *effect*, inferred with **effect variables**.
- **Row-polymorphic effects** — Leijen (*Koka: Programming with Row-Polymorphic
  Effect Types*, 2014); Rémy / Wand (extensible rows). Medaka's
  `<l₁,…,lₙ | μ>` uses row polymorphism, but not Koka's duplicate-label algebra:
  Medaka joins same-label authorities and has no in-language handlers.
- **Effects as capabilities** — Brachthäuser, Schuster, Ostermann (*Effects as
  Capabilities*, 2020); the object-capability model (Miller). An effect is the
  *requirement of an authority*; the program cannot perform it without the
  ambient permission, and the **host is the handler** that grants or denies at the
  module boundary.
- **Abstract interpretation** — Cousot & Cousot (1977). A parameterized effect's
  parameter is an *abstraction* of a concrete authority value; the abstraction
  function α must be a **sound over-approximation** (a Galois connection), which is
  exactly what makes the no-exfiltration guarantee hold.

Deliberately **out of scope, permanently** (decided, not omitted): algebraic-effect
**handlers** / delimited continuations / `resume`; typed-error (`Throws E`) effects.
Medaka takes effect *tracking* and rejects effect *handling*: `Result` is the
canonical error representation and `panic` is the sole unrecoverable escape. See
§7 for why the handler's role is played by the host, not by in-language control flow.

Terminology bridge (Medaka surface → this document; no implementation terms):

| Medaka surface | This document |
|---|---|
| effect row `<IO>` / `<Net "h/*"> ` / `<IO ∣ e>` | effect row `φ` |
| effect label `Net`, `IO`, `Rand` | effect/operation label `L` |
| literal parameter `"a.com/*"` | refinement-domain element `p ∈ 𝔻_L` |
| named authority parameter `path` | scoped authority variable `κ : Authority 𝔻_L` (§4.1) |
| bare label `FileRead` | unconstrained authority `⊤_𝔻_L` |
| row tail `… ∣ e` | effect-row variable `μ` |
| `effect Net Prefix` | label declaration binding `L` to domain `𝔻_L` |
| kind annotation `(e : Effect)` on a declaration head | the kind `Effect` of §6.1 |
| pure (no annotation) | the empty closed row `⟨ ⟩` |
| the known-prefix analysis (`α`) | the abstraction function `α : Expr → 𝔻` |
| `check-policy` / capability manifest | manifest extraction `M(·)` (§7) |
| the Wasm host / platform | the **handler** — the capability grantor (§7) |

A note on **orthogonality to dictionaries.** Effects coexist with Medaka's
qualified-type (interface/`=>`) system specified in
[`DICT-SEMANTICS.md`](DICT-SEMANTICS.md). The two are *independent*: dictionaries
are evidence routed by label/method identity; effect parameters are **compile-time
terms that ride on the row**, related by authority constraints and never routed. This document
suppresses the predicate context `P` of the dictionary spec; a full judgment is
`P ∣ Γ ⊢ e ⇝ e' : τ ! φ`, and the effect rules below thread `φ` orthogonally to
the `P ⇝ e'` translation.

---

## 1. Source language (the effectful fragment)

We model what bears on effects. Types now carry effects on every arrow, and
schemes quantify **type, effect-row and authority variables**:

```
p   ::= ⊤_𝔻 | … domain-specific elements …      -- parameter from a domain 𝔻 (§2)
q   ::= p | κ | q ⊔ q | {axis = q, …}             -- domain-typed authority term (§4.1)
a   ::= L · q                                    -- atom: label L refined by authority q
φ   ::= ⟨ a₁ … aₙ ∣ μ? ⟩                         -- effect row: atom set + optional tail var μ
τ   ::= α | T τ̄ | τ₁ →^φ τ₂ | (τ̄)               -- monotypes; arrow carries a latent effect φ
                                                -- T τ̄ may include an effect-row argument (§6)
ρ   ::= τ                                        -- (qualifiers from DICT-SEMANTICS suppressed)
σ   ::= ∀ᾱ. ∀μ̄. ∀κ̄. C ⇒ (ρ ! φ_force)          -- binding scheme with residual authority constraints
```

Authority indices have kind `Authority 𝔻`; a qualified value type `τ @q` records
an upper bound on that value's domain-directed abstraction, not an exact runtime
singleton. These annotations erase. Strict bindings use `φ_force = ⟨ ⟩`.

- An **arrow** `τ₁ →^φ τ₂` reads "a function that, *when applied*, may perform
  `φ`." `φ` is the **latent** effect — it is discharged at application, not at
  closure construction (closing over an effectful body is pure; *calling* it is
  not). The empty closed row `⟨ ⟩` is a *pure* function.
- An **effect row** `φ = ⟨ ā ∣ μ ⟩` is a finite set of atoms `ā` with **at most
  one atom per label** (canonical form; same-label atoms are merged by the domain
  join `⊔`, §2), plus an optional **tail variable** `μ`.
  - `μ = ·` (absent) ⇒ **closed** row: exactly `ā`.
  - `μ = ρ` (present) ⇒ **open** row `⟨ ā ∣ ρ ⟩`: `ρ` can absorb further atoms.
- A **label environment** `LE` records, for each declared label `L`, its
  **domain** `𝔻_L` (§2). Every label is a host capability (§7). Built-in
  labels and `effect`-declarations populate `LE`.

A written row without a tail is closed. A named tail in a declaration is
universally quantified; a fresh inference tail is flexible. These roles must
remain distinct through checking and instantiation (§5.1).

---

## 2. Effect rows and the refinement-domain lattice

This is the first half of the parameterized-effect story: **what a parameter is**.

### 2.1 Domains

A **refinement domain** `𝔻` is a bounded join-semilattice with a partial meet:

```
𝔻 = (P, ⊑, ⊤, ⊔, ⊓)
    ⊑ : P × P → Bool          -- refinement order (decidable)
    ⊤ : P                      -- the unconstrained / maximal-authority element
    ⊔ : P × P → P              -- join: least over-approximation of two authorities
    ⊓ : P × P → P ∪ {⊥}        -- meet: greatest common authority, ⊥ if disjoint
```

subject to the laws: `⊑` is a partial order; `⊤` is the top (`p ⊑ ⊤` for all
`p`); `⊔` is the least upper bound and `⊓` the greatest lower bound w.r.t. `⊑`;
`⊔` is total (saturating to `⊤`), `⊓` may be `⊥`. **Higher in `⊑` means *more*
authority.** `⊤` = "any authority." A render `drender : P → String` produces the
manifest text (§7). This is exactly the abstract-domain interface of abstract
interpretation; a label's parameters live in *one* such domain, fixed by the
label's declaration.

The canonical domains (the spec defines the **family**; the implementation may
realize a prefix of it — see the audit):

| Domain | Elements | `⊑` | `⊔` | `⊓` |
|---|---|---|---|---|
| **`Unit`** | `()` only | trivial | `()` | `()` |
| **`Prefix`** | a string pattern (an exact element, or one ending in `*`), or `⊤` | structural prefix-containment, of lexically normalized paths for `FileRead`/`FileWrite` (§2.3) | longest common prefix, saturating to `⊤` (inexact: a row keeps both patterns, §2.2) | the more specific, or `⊥` if neither contains the other |
| **`Set`** | a finite set of strings, or `⊤` | `⊆` | `∪` (saturating to `⊤` past a cardinality cap) | `∩` |
| **`Product`** | a tuple of sub-domains, e.g. `Net = Host(Prefix) × Method(Set)` | pointwise | pointwise | pointwise (⊥ if any component ⊥) |

`Unit` is the *atomic* label of v1 (an unparameterized effect is `L · ()`); it is
the degenerate one-point domain. Everything below is stated **domain-generically**:
the row machinery (§3–§5) is written against the `𝔻`-interface and is identical
for every domain. Adding `Set`/`Product` is a new domain instance plus a parser
clause for its literal syntax — **no change to unification, the escape check, or
the manifest extractor.** That domain-parametricity is the whole point.

### 2.2 Rows as domain-indexed maps

Canonically, a row's atom set is a finite **partial map** from labels to
authorities, `ā : L ⇀ A_L`. An authority of `L` is a finite **antichain** of
elements of `𝔻_L`: a set in which no member covers another. The label admits
what any member admits. Two syntactic atoms on the same label are one atom
whose authority holds both parameters, less any member another covers.
(Distinctness holds *across* labels only; within a label the canonical form is
the antichain, otherwise the order in §2.4 is ill-defined.) A v1 atomic label
`Foo` is exactly `Foo · {()}`.

A label keeps a set exactly where its domain's join is inexact, in one
normal form that depends only on the elements, never on the order they were
written or joined in:

- Unit and Set members always merge by `⊔`, which is exact (`{A} ⊔ {B} = {A, B}`).
  These labels hold one element.
- Prefix patterns never merge; the maximal ones are kept.
- Products: a tuple another covers is dropped, and the rest are grouped along
  one Set axis, the last by name among them. Tuples written equal on every
  other axis share one set of that axis's members, less those a covering
  group already holds. `Host="a.com/*" Method={"GET"}` beside the same host
  with `{"POST"}` is one element with both methods; beside `Host="b.com/*"`
  it stays two, since their pointwise join would admit POST to a.com. Two
  spellings of one set can keep different forms (`X={"1", "2"}` against
  `X={"1"}` and `X={"2"}`); they are equal as authorities, since each covers
  the other.
- Elements of different domains have no join. An authority that mixes them,
  such as a qualifier's Prefix literal joined into a Set label, is the label's
  whole domain, never one element with the others dropped.

So `<Net "a.com/*", Net "b.com/*">` admits those two hosts and nothing else.
Their join would be `Net` (the longest common prefix is empty), which admits
every host. Likewise `<FileRead "cfg/a/*", FileRead "cfg/b/*">` does not admit
`cfg/secret`, which their join `cfg/*` would.

A set is never folded into a wider element, so no bound ever admits more
than it states. The one widening is the abstraction of a value (§4): α may
over-approximate what a string denotes. When a value's authority, the join of
its branches, would hold more than 16 elements, α folds it by `⊔` into one
element that covers them all. A value is never a bound, so this widens
nothing a signature wrote. It keeps each value's set small; without it, a
chain of optional appends holds exponentially many elements. Every other set
stays exact at any size: rows, solutions, policies and manifests.

What may be written in source is capped: at most 16 elements of one label, as
written, and at most 16 members in one Set. A written bound past either cap
is refused (`T-EFFECT-PARAM`). That covers:

- a row in a signature (a top-level or interface method signature), an
  expression's annotation, a data field or a type alias;
- a qualifier or index join;
- a Set literal;
- Set members written across atoms that merge into one set.

Each element written in those places is also validated against its domain.
A policy's entries are not capped: they are read exactly, so a manifest of
any size is accepted back as a policy.

### 2.3 The `Prefix` domain and the delimiter discipline

`Prefix` is the security-critical domain (hosts and paths). Its parameter is a
pattern; `⊤` = `None` (any). The refinement order:

```
p₁ ⊑ p₂   iff   p₂ = ⊤,
             or  p₂ is a pattern (ends in `*`) and p₁'s concrete part STARTS WITH p₂'s concrete part,
             or  p₂ is an exact element and p₁ = p₂
```

An element written without a trailing `*` is exact and admits only itself:
`"/etc/host"` does not admit `/etc/hostname`, `"/etc/host*"` does.

so `Net "a.com/api/v1" ⊑ Net "a.com/api/*" ⊑ Net "a.com/*" ⊑ Net ⊤`. **Raw-prefix
matching is unsound for authority** — `"a.com"` is a string-prefix of
`"a.com.evil.com"`, so a bare prefix would silently grant a sibling host.
The domain therefore reads a pattern as either an exact element or an explicit
trailing `*`. `Net "a.com/*"` matches `a.com/...` but **not** `a.com.evil.com/...`.
An exact element (no trailing `*`) admits only itself: `Net "a.com"` does not
admit `a.com.evil.com`. The empty string is rejected. Full scheme/host/port/path structure is
the `Product` domain; `Prefix` is its sound, coarse one-axis approximation. Only
trailing-`*` wildcards are admitted — general globs/regex break decidability of
`⊑` and are rejected.

So a `*` that is not the last character of an element is no wildcard, and source
does not write one: in a row, a qualifier or an authority argument, on a `Prefix`
label or a `Prefix` axis, `check` refuses it at the element (`T-EFFECT-PARAM`,
`test/effect_builtin_param_fixtures/interior_star_reject.mdk`). There is no escape
for a literal `*`. A value can still hold one, since a file name can: the element
derived from `readFile "a*b"` is exact, a manifest prints it, and a manifest is
accepted back as a policy, so a policy may name it, with the same exact meaning. A
name that ends in `*` is the exception. No element spells it alone, so the element
derived from `readFile "d/a*"` is the pattern, and a manifest, a policy and a built
binary's profile all read it as one: every name in `d/` that begins with `a`. That
is wider than what the call reads, and never narrower. A
`Set` member is a name, where `*` is an ordinary character.

**A file path is confined by the place it names, at the call.** The order above
is on strings, and a string is not a file: `"cfg/" ++ "../secret.txt"` lies
within `"cfg/*"`, and the operating system resolves the `..`. So each
parameterized file extern receives the authority granted at its call (§8) and
refuses a path unless some granted element admits it. An element admits a path
first by its text and then by a walk of the file system:

- *By text.* The path is made absolute over the working directory, with empty
  and `.` components dropped, and is read as the checker reads it (below): a
  `..` removes the component before it. Read so, it must lead into the
  element: be an exact element's own text, or lie under a pattern's directory
  with a next component that begins with the stem. A `..` that would remove a
  component of the pattern's directory, or the component a stem admits, puts
  the path outside the element whatever the file system holds:
  `cfg/sub/../a.txt` leads into `"cfg/*"`, and `cfg/../cfg/a.txt` does not.
  Nothing is looked up for a path that fails here.
- *An element has two texts.* One is the element as written, made absolute the
  same way. The other is its canonical form (below), taken when its authority
  is: for the call's own grant at the call, and for a declared bound once,
  when the bound is entered (below). A path may lead into either, so a path
  can be spelled through a link the element is spelled through. A path that
  leads into the written text is admitted only while that text still leads to
  the directory the canonical form names. Where that directory can no longer
  be opened, "no file" is the element's answer only while the written text
  still names it, and a text that has come to name another directory is
  refused.
- *By walking.* The directory the canonical form names is opened with no link
  followed, so a component of it that has become a link admits nothing. The
  rest of the path is walked beneath that directory, one component at a time.
  A `..` returns to the directory before it and never above the element's
  directory. A symbolic link whose target is a relative path is followed from
  the directory that holds it, under the same rule: one that leads out of the
  element's directory is outside the element, even when another element
  admits where it leads. A link whose target is an absolute path is outside
  every element, wherever it leads. At most 40 links are followed beneath
  the element's directory. A link in the element's own spelling was followed
  when the authority was taken and is not among them in a built binary and
  under `medaka run`; the tree evaluator and the wasm host make the call by
  path, where the system counts it. Under a
  stem, the component the stem admits is never a link that is followed. What
  the walk reaches is a *place*: a name in a directory, or a directory itself.
- An extern that acts on an entry rather than on what it names (`removeFile`,
  `removeDir`, `rename`, `renameLink`, `makeDir`, `createSymlink`) does not
  follow a link at the last component: its place is that name in the
  directory the walk reached. That holds for a path whose text ends in a
  name. A path that ends in a name and then `/` is judged both ways: by what
  it leads to, its last component followed, and by the entry of that name,
  which is what the call is made on. So `removeDir "cfg/link/"` is refused
  when `cfg/link` leads outside the bound, and is the system's `ENOTDIR` when
  it leads inside, since the entry is a link and no directory; and
  `removeFile` of such a path removes nothing. Where the walk cannot follow
  the link (it leads to itself, into a missing directory or through a file),
  the call is not made and returns the walk's error. A path that ends in `.`
  or
  `..` names a directory by itself, and such an extern makes, removes and
  moves no such entry, as the system does not.
- `setFileMode`, `isSymlink`, `readLink` and `pathEntryExists` act on the
  entry for a path that ends in a name, and on what the path leads to for
  any other spelling: `setFileMode "cfg/link/"` is refused when `cfg/link`
  leads outside the bound.
- Any other extern follows a link at the last component as it follows one on
  the way. A path that ends in `/` or `.` names a directory to it: what the
  path leads to must be one, and a write to such a path makes no file. A link
  at the last component whose target is absent, in a directory that is
  there, names no place: a write through it is refused, and a read finds no
  file (`ENOENT`, and `False` from `fileExists`), as the system answers.
- An exact element admits the path whose text is its own. To an extern that
  acts on an entry it admits the entry it names: `removeFile "latest"` under
  the grant `"latest"` removes a link of that name, and never what the link
  points at. To any other extern it admits the file it led to when its
  authority was taken, and a link found at that file's place later admits
  nothing. An element that was a link with no target then led to no file. To
  a read it admits the place the link pointed at: the read finds no file while
  nothing is there and the link still points there, reads the file once one
  is made there, and is refused once the link points elsewhere or a file
  stands where the link was. A reader opened there and `canonicalizePath`
  are admitted as the read is. To a write it admits nothing. The same holds
  of a link with no target above the last component (`cur/f`, with `cur` the
  link), and of a pattern whose directory is reached through one (`cur/*`).
  An element that led to nothing for another reason (a link to itself, a link
  through a file) admits nothing, to a read either. A pattern `d/s*` admits what lies in `d` under a first component
  that begins with `s`, and `*` alone admits every path. A pattern whose stem
  `s` is empty also admits `d` itself. To an extern that acts on an entry,
  and where no directory is at `d` yet, that is the name `d` has in the
  directory that holds it, so `makeDir "out"` under `"out/*"` makes the
  directory. A link at that name is another entry, which the pattern does not
  admit.
- Every authority a call is under must admit it: its own grant and each
  declared bound around it (below). Those that name a place must name the
  same one. A grant that is exactly the call's path, which is what a literal
  path derives, says nothing the path does not, and is not asked.
- The empty path is refused, and so is every path under the empty authority,
  which a call receives as the one empty element. An element that is empty,
  or whose directory has no canonical form when its authority is taken and
  points at no place to read (above), admits nothing.

A file extern then acts at the place it was judged at. One that opens a
file's contents, lists a directory or opens a stream opens the name in the
directory the walk holds, with no link followed. One that acts on an entry
makes its call on that name in that directory. One that asks what a file is,
or sets its mode or its time, takes the file at that name with no link
followed and acts on what it took. A name that changes after the check does
not move the call. Each read and write of an open stream judges the stream's
name again. The file is open, so a name that is no longer there ends no stream.
One whose way leads out of an authority does, even when it comes back in, and so
does one that has become a link to nothing. §7 ("Check, then use") says where this stops.

**The canonical form** is what an element is taken as, what a program started
under `Exec` is judged by (below), and what judges a path whose text lies under
`/proc`, or is one of the names `/dev` has for the process's own descriptors
(`/dev/fd`, `/dev/stdin`, `/dev/stdout`, `/dev/stderr`), where a link is not
an ordinary link:

- The canonical form of a path is its `realpath`, with `..` and every symlink
  resolved. A path that does not exist yet (a file about to be written) is the
  canonical form of its deepest existing ancestor followed by the remaining
  components, none of which may be `..`; if the first of them exists but does not
  resolve (a dangling or looping symlink, whose target could lie anywhere) the
  path has no canonical form. An element taken for an extern that acts on an
  entry is the canonical form of the entry's directory followed by the
  entry's own name.
- A path has no canonical form, and is refused, when the file it reaches is
  not the file its canonical name reaches. On Linux a link such as
  `/proc/<pid>/root` leads into the file tree another process sees, and its
  text names a place in the program's own.
- A pipe, a socket or an anonymous inode the process holds open has no place in
  the filesystem, and Linux names it by a link such as `/proc/self/fd/0`, whose
  text is no path (`pipe:[4026]`). A path that ends at one has the canonical form
  of that link itself. Such a link reaches a file while its text, read as a path,
  reaches none; a link a program makes with text of that shape is an ordinary one.
  A file whose name was removed while one of the process's own descriptors
  holds it is named the same way: its link's text is the path it had and
  ` (deleted)`, which leads nowhere or to a file made there since. Under the
  kernel's hold only an exact element that names the descriptor admits it: a
  pattern over the descriptor directory is given no rule. A path that
  ends at such a descriptor (`/dev/stdin` with a shell's here-document on it)
  has the canonical form of the descriptor's link, so the grant that admits
  the file is one that names the descriptor. No other link of `/proc` has this
  form, and no program is started by it: `runCommand` on such a path is
  refused under any `Exec` bound.
- For such a path an exact element admits the path whose canonical form
  equals its own, and a pattern `d/s*` a canonical path that begins with the
  canonical `d` followed by `/s`. A path with no canonical form is refused.

The refusal is `Err "ENOTCAPABLE: <path> is outside the granted authority [<elements>]"`,
or, for the empty path, and a write through a link whose target is absent, at
a place the authority would admit to a read,
`Err "ENOTCAPABLE: <path> cannot be resolved to a real path, so the granted authority [<elements>] cannot admit it"`,
from an extern that returns a `Result`, and a panic with the same text, no token,
from `fileExists`, whose answer could otherwise be mistaken for a real one. A
link whose target is absent and would lie outside a pattern is outside it, to
a read as to a write: the target is not looked at. `<path>` is the path as the program wrote it,
also when the file it named was moved elsewhere while the call held it: a
refusal never names a place outside the authority. A component that is
absent on the way, in the path or in a link's target, or is no
directory, is the operating system's error and no refusal: the call is not
made and returns that error, and `fileExists` and `pathEntryExists` answer
`False`. So is a path that leads more than 127 directories below its
element's (`ENAMETOOLONG`), and a path of 4096 bytes or more, however short
the place it names: it is judged by that place first, so one that leads out
is refused. An element of 4096 bytes or more names no place and admits no
path, so a path that long written as a literal is refused. The whole domain
confines nothing.

A read of a path that leads to nothing through a link of an element's own is
the system's "no such file" only while the path points at the place it pointed
at when the authority was entered. Pointed elsewhere since, it is refused, in
the same words whether or not anything is there. Where several authorities
refuse, the refusal names the innermost that refuses by the path's text, or
by an element spelt with no link of its own, and else the outermost: an inner
authority's answer could otherwise tell of a place an outer one does not admit.

**For the path labels, the order compares normalized paths.** `FileRead` and
`FileWrite` are the labels whose element is always a path, so
the checker reads their elements as the runtime does, as far as it can without
the file system. Their normal form is lexical: empty and `.` components are
dropped, a `..` at the root of an absolute path stays at the root, and a
relative path whose `..` climbs above the working directory keeps it as a
leading component, which the runtime resolves the same way. A pattern `d/s*` is
`d`'s normal form followed by the stem `s` as written, and `*` alone admits
every path.

A `..` that follows a named component is not resolved. Whether `x/..` is the
directory holding `x` depends on the file system: when `x` is a symlink it is
the parent of the link's target, which can be anything. So an element whose
normal form holds a `..` after a named component (`"a/../data/x"`,
`"data/sub/../x"`, `"data/../*"`) *pops*. A popping element is never within
one that does not pop, nor one of those within it: `"x"` and `"data/../x"` are
two elements, and neither holds the other. Two popping elements are compared
by the rule below with nothing resolved, each `..` a component like any other,
and no `..` may follow the pattern's directory: `"data/../x"` and
`"data/../sub/*"` are within `"data/../*"`, the pattern written with the same
`..`, and `"data/../sub/../x"` is not. A popping element is within the whole
domain, as every element is. For two elements that do not pop, or two that do:

```
p₁ ⊑ p₂   iff   p₂ = ⊤,  or  p₂ is `*`,
             or  both are exact and their normal forms are equal,
             or  p₂ = d/s* and p₁'s normal form is d itself (when s is empty),
                 or lies under d with a next component that begins with s and is not `..`
                 (for a pattern p₁ = d₁/s₁*: d₁ = d and s₁ begins with s, or d₁ lies so under d)
```

So `"data/./x"`, `"./data//x"` and `"data"` against `"data/"` are equal or
within as expected, while `"data/../" ++ leaf`, `"a/../data/" ++ leaf` and
`"data/sub/../x"` are not within `"data/*"`. A path whose normal form climbs
above the working directory (`".."`, `"../x"`) is within no bound inside it, and
a relative path is never compared with an absolute one. A `..` in a part of the
value the abstraction cannot see (`"data/" ++ name`) is refused by the runtime,
as before. An element keeps the spelling it was written or derived with, since a
later suffix extends that spelling; it is rendered with every component before
its last `/` normalized and a popping `..` kept as written (`"a/../data/*"` for
`"./a//../data/" ++ leaf`), which a host that resolves it physically reads
correctly, and a manifest grants an element that climbs above the working
directory as the bare label. Every other `Prefix` label keeps the textual order
above, the built-in ones whose element is not a path (`Net`, `FFI`) and every
user label (`effect Store Prefix`): there `..` is two characters.

**An `Exec` element names a program.** One with a `/` before any trailing `*`
is a path, compared in the normal form above: `"/usr/bin/../sbin/x"` is not
within `"/usr/bin/*"`, and `"/usr/bin/./env"` is. One without is a *name*, which
the runtime looks up in `PATH`. `"git"` admits that name, and `"git*"` the names
that begin with `git`. A name and a path are never compared, since what `PATH`
gives is a runtime fact, so only `*` and the whole domain admit both. A suffix
with a `/` makes a path of a name: appended to a name pattern where the checker
can see it (`tool ++ "/x"` for `tool : String @Exec "usr*"`), the result is the
whole domain, and in a part the abstraction cannot see (`"git-" ++ name`) the
runtime judges the file that would run. `"./git"`
is therefore not `"git"`: it is the file `git` in the working directory. Its
normal form drops the `.` as every path's does, and its rendering keeps `./` in
front of a relative path that has no other `/`, in a row, a manifest and a
policy.

The runtime holds each start of a program to its grant and to the declared
bounds in force, as it holds a file operation, by the real file that would run:

- A program written with a `/` is judged by its canonical form. One written
  without is looked up as `posix_spawnp` does, in the directories of `PATH` in
  order, and judged by the canonical form of the first executable regular file
  found.
- A program written as a path is read by its text first, as a file path is
  (above): made absolute over the working directory, with empty and `.`
  components dropped, where a `..` removes a component of the working
  directory's own. Any other `..` stays in the text, and a path that keeps
  one is refused before its canonical form is taken. The system would pass
  through whatever is at the components before that `..`, so the canonical
  form would tell whether they are there. `./bin/../bin/tool` is refused
  under `"./bin/*"`, and so is `./bin/tools/../tool`: a program path is not
  walked beneath a directory the runtime holds, as a file path is, so no
  `..` is known to stay inside one. An authority leaves such a path to its
  canonical form when it holds `*`, or when the path leads into one of its
  elements by that element's own spelling, so that the path passes only the
  names the element passes: an exact element that is the path's own text,
  or a pattern whose directory as written the text begins with, where no
  `..` follows the directory (`"./sub/../bin/" ++ name` under
  `"./sub/../bin/*"`). Where the working directory has no path the runtime
  can read (it was removed, or its path is longer than the system gives), no
  `..` of a relative program path is settled by the text, and no text is
  compared: every authority refuses a relative path that holds a `..`, but
  one that holds `*` or an exact element written exactly as the path is,
  which leave it to its canonical form.
- An element that is a path is read as a file element is. An exact name is the
  file `PATH` gives for it, and a pattern `s*` without a `/` is, for each
  directory `d` of `PATH`, the files of `d` itself whose names begin with `s`:
  a name holds no `/`, so a file under a directory of `d` is not one of them,
  whatever that directory is called. A program written as a path is judged
  by its real file too, so such a pattern admits one whose real file is among
  those. The elements of a declared bound are taken once, when it is entered,
  so a program that appears earlier in `PATH` afterwards is not the one the
  bound names. An exact element that is a link admits what the link names;
  under a pattern a link is judged by the file it leads to, which must itself
  be one the pattern admits.
- A program path is refused when its way strays: when one text on it, the
  path's own or the target of a link it passes, enters a name and then leaves
  it by a `..`, and that name is a directory the authority neither admits
  programs under nor passes on the way to one. Whether the program is there
  would tell whether that directory is. A `..` a link's target begins with is
  none of these, and a link with an absolute target is followed, so a link
  that leads to another link outside the bound and by it back in
  (`/usr/bin/awk`, by `/etc/alternatives/awk`) is admitted by what it leads
  to. An element of a declared bound entered while other `Exec` bounds are in
  force is judged by each of them in the same way, and one that strays admits
  nothing. An element whose own text strays admits the paths that pass it by
  that text, while each link on the way has the text it had when the bound was
  entered, or one that names no directory and no link but those on the way to the
  element's own file. A path that matches a file element by the element's spelling is held
  to the same. A refusal says that a link leaves and comes back where a link's text
  alone shows it.
- What is executed is the file that was judged, by its canonical path, with
  `argv[0]` as the call wrote it. The name is not looked up again. With a
  bound or with none, a name is looked up once, by the runtime: the first
  regular file in `PATH` that this process may execute is the program, and
  the search does not go on to a later one when that file cannot be started
  (its interpreter or its loader is missing, or it is no program).
  The file is handed to the system as it is: one the system runs as no
  program (a text with no interpreter line) is not given to a shell, and the
  call has the result of a program that could not be started
  (`Ok (127, "", "Exec format error")` from `runCommand`).
- A program written with a trailing `/` or `/.` is judged as the path it is
  and then starts nothing, as it starts nothing under no bound: the system
  takes such a name for a directory, and the canonical form, which has lost
  that ending, would name a program.
- A name that `PATH` gives no program for has no file to judge. It is judged by
  its text: an exact name admits itself, a name pattern the names it begins, and
  `*` every name. When every authority admits it the call has the result it has
  under no bound (`Ok (127, "", …)` from `runCommand`), and otherwise it is
  refused. A path that names no file has a canonical form all the same (above),
  and is judged by it.
- A refusal is `ENOTCAPABLE` in the wording above: an `Err` from `runCommand`,
  one for each refused row of `runCommandBatch`, and from `process.start` and
  `process.submit` an error of the kind `NotCapable`, with no child created.
  Where several authorities refuse a start it names the outermost. That a path
  cannot be resolved is said only when the place it stops at is one the
  authority admits, or the program has no name; otherwise the path is outside
  the granted authority, whatever is at that place.

A bound says which program file starts. The runtime's checks do not follow
the child; on Linux the kernel holds it to the run's bounds under
`medaka run --policy` and in a built binary (§7), and elsewhere it is not
confined. It inherits the environment, the working directory and the standard input that
`runCommand` gives it: an `Exec` authority already covers whatever the program
does. The check and the execution are two steps, so another process that
replaces the file, or a directory on the way to it, between them can change what
runs. The directory a child of the `process` module starts in is not such a
gap: `process.workDirAt` resolves its links under `FileRead`, and the launch
opens the resolved path with no link followed, so a link put there since is
a failed launch and a real directory moved there is the one entered.

**A `Net` element names a host as text.** The externs that take a host
(`netResolve`, `netTcpConnect`, `netConnectStart`, `netTcpListen`) receive the
grant of the call, and the runtime judges the host against it and against every
declared `Net` bound in force before it looks the name up or opens a socket:

- Host and element are compared in a normal form: ASCII letters in lower case,
  and an exact host without the one `.` that may end it. Nothing is decoded,
  resolved or rewritten beyond that, so another spelling of an address
  (`"127.1"`, `"0:0:0:0:0:0:0:1"`) is another name.
- An exact element admits the host with its normal form. A pattern `s*` admits
  each host whose normal form begins with that of `s`, and `*` admits every one.
  The empty element admits nothing, and neither does one that holds a NUL.
- The empty listen address is every interface. The checker charges it the
  whole label, so a program that listens there declares `Net` with no
  parameter. Of the elements a bound holds at run time, only `*` admits it.
- A refusal is `Err "ENOTCAPABLE: …"` in the wording above.
- An extern that takes a socket or a listener judges nothing: the index of the
  handle carries the authority it was opened at, and a connection a listener
  accepts is at the listener's.

The checker compares the text as written, without this normal form, so it
refuses `"API.example.com"` within `"api.example.com"`, and everything it admits
the runtime does too, with one exception: `"a.com."` lies within `"a.com.*"` as
text and not in normal form, and the runtime refuses it.

The bound holds names. Which address a name leads to is not judged: the
resolver's configuration, its search domains, `/etc/hosts` and the answer of a
name server that changes between two calls all stand outside it. A program held
to `"api.example.com"` reaches whatever address the system gives that name.

`fetchText` names a URL, which its host judges as text, in no normal form, since
most of a URL depends on case. A pattern must begin the URL as written and also
as `fetch` resolves it, so `"https://a.com/public/../x"` is refused under
`"https://a.com/public/*"`, which the checker's order admits. An exact element
admits its own text, and not when the path holds a `.` or `..` segment in any
spelling `fetch` resolves (`%2e`, a `\` for a `/`, a tab or a line break inside
one): the request would go to another path than the element names. So a row or
a manifest that names `"https://a.com/public/%2e%2e/x"` names a URL no call
reaches, and a policy that admits it as text admits no request. Under a grant or a
bound that leaves some URL out it follows no redirect, because nothing has
judged the target; the call is an `Err` that begins `ENOTCAPABLE`. A URL whose
host `fetch` reads as an IPv4 address that the URL does not spell, such as
`http://127.1/` or `http://010.0.0.1/`, is an `Err` that begins `EINVAL` under
any grant that admits the URL as written: the label is charged at the text,
and the address is another name. An IPv6 address that holds an IPv4 one
(`[::ffff:127.0.0.1]`) is spelled by the URL and is judged as written.

The `FFI` parameter has a grammar of its own at a declaration: in an extern's
own row it is `"HOST"` or `"HOST/LIBRARY"` with HOST `c` or `js` and a non-empty
LIBRARY, each atom must have a `bind` clause for its host, and each written
`bind` clause's host must be named by an atom: the binding a target calls is
then one its row, and so its manifest, names. The atoms are those of every
row the signature's arrows carry. A written row is read in two places:
before an arrow's result, and first in a binding's type, in each case as
written or as an alias leads with it (`Int -> Out Int` where `Out a` is
`<Stdout> a`). Anywhere else nothing would carry its atoms, and it is refused
on every type that is written, an extern's signature and a definition's
alike: a second row under the one that was read (`<A> (<B> T)`, or `<A> N T`
where the alias `N a` is `<B> a`), and a row in a type argument, an alias's
argument, a tuple's component, an arrow's parameter or a constructor's field
(`Int -> Id (<FFI "c"> Int)`, `List (<Stdout> Int)`), and a row leading a
property parameter's type, an impl's head or a predicate's argument
(`impl Sz (<Stdout> Int)`, `requires V (<Stdout> a)`, `V (<Net "x"> a) => …`):
an instance is chosen by the type under the row, and a method performs what
its interface's signature says, so such a row would say nothing. An `Effect`
parameter's argument is a row, written
bare (`Later <Stdout> Int`) or before a type nothing reads
(`Later (<Stdout> Unit) Int`); a row in that type is refused too. A row that
writes nothing (`<>`) is passed over. So the atoms a signature shows are the atoms
its scheme, its manifest and a built binary's profile hold. On any other
signature, and in a policy, the parameter remains a `Prefix` element compared as
text, so `"c*"` admits `"c"` and `"c/lib"`, `"c"` admits only `"c"`, and `"c/*"`
does not admit `"c"`.

The runtime confines each call against its own grant, the element the checker
derived at the call site, and every enclosing closed declared file, `Exec` or `Net` row. These
are separate checks: both the call's grant and each declared bound must admit
the physical target. Thus `"data/link/" ++ name` under `<FileWrite "data/*">`
cannot follow a symlink from `data/link` to a directory outside `data`, even
though the call's own grant is `"data/link/*"`. A bound remains active through
helpers and callbacks; a function value checked against a bounded arrow retains
that bound when it is applied later. A row with an open tail is bounded by its
file elements joined with those its tail stands for at the call, which the
caller supplies (below).

A row bounds a run by the authority it has at each file label, and a written
`IO` stands for the labels the target grants, each whole (§7). So
`<FileRead "cfg/*", IO>` is a row with the whole `FileRead` domain and imposes no
`FileRead` bound: its body may read any file, and its row and manifest say so.
Each call is still held to its own grant and to the bounds around it. Under a
target that grants no file label the narrow atom bounds as it does alone.

**A declared bound names the files its elements named when it was entered.**
The runtime takes the canonical form of each element of a bound once, and
judges every path by those forms until the bounded body returns. A
program that may write a name one of its own bounds is spelled through (a
pattern's directory, which the pattern admits as an entry, or an exact
element) could otherwise put a link there and move the bound with it. The body
of `main` is bounded by its row, declared or inferred (§7), and is entered
before the body performs anything, so every file a run reaches lies
within what its manifest named when the program started. An implementation may
enter a bound with forms it took for an earlier bound of the same elements when
the program has performed no host operation since. An element that has no
canonical form when it is taken admits nothing, but for a read at the place a
link with no target pointed at (above). An element entered inside another bound
of its kind is judged by that bound first, by its text and by walking, as a
call's path is. One the enclosing bound refuses, because a link on its way leads
out of it, has no canonical form here, even when the way comes back in: where
it leads rests on what stands outside. Entering a bound that is
already in force, one of the same kind with the same elements, changes
nothing: the body runs under the forms that bound was taken with. Three things
follow:

- A bound that is not in force when it is entered is taken again. A function
  that put a link under its own bound during one call is bounded on its next
  call by what the link then names, and by every bound that encloses it,
  `main`'s included. Only a function whose row carries `FileLink` can do that
  (below).
- A function that calls itself, or a function with the same bound, stays under
  the bound it entered. A recursive bounded function takes its forms once, and
  a link it re-points inside the bound does not move the bound for the calls
  it makes.
- A link that something other than the program re-points during a run is not
  followed by a bound already entered: a path through it is refused.

**Making or moving a symbolic link is a label of its own.** A link changes
what a name resolves to, so the two externs that put one somewhere perform
`FileLink` besides `FileWrite`: `createSymlink`, and `renameLink`, which moves
an entry that is a link and refuses any other. `rename` refuses a source that
is a link (`ENOTCAPABLE`); a destination that holds one is replaced like any
other entry, which removes a link and moves none. `FileLink` is atomic, a host
label, and one of the labels `IO` stands for. A program whose manifest has no `FileLink`
therefore makes no link and moves none: the links it meets are the host's. One
route remains to it, and it is `rename`'s: a relative link reads its text
against the directory that holds it, so renaming that directory changes what a
host-made relative link names. A path through such a link is still checked
against every bound as it was entered.

**A function runs inside the file bound of its own row, from where it is made.** The body
of a function, a lambda, a clause or a method runs inside the bound of the row its type
ends with, whether that row is written or inferred, and a function of several clauses or
branches bounds each of them by the joined row. So a function needs nothing from the place
that calls it, stores it or passes it on: in `(cfgReader, other)`, handed whole to a
function that takes a `(Unit -> <e> a, b)`, `cfgReader` reads what its own row admits.
A clause whose guards all fail goes on to the next clause: the bound holds the guards, the
clause's `where` values and its answers, and not the step to the next clause.

**A row with a tail is bounded by its elements joined with what the tail stands for.** In
`withConfig : (String -> <e> a) -> <FileRead "cfg/*" | e> a` the body performs its own reads
and the callback's, and the callback's are whatever a caller chose `e` to be. The body runs
inside the join of the two: the `FileRead` elements its row writes, and the `FileRead`
elements `e` stands for at the call. The caller passes those, as it passes a named
authority's (§8). A use at a closed row passes that row's elements of the label; a caller
whose own row has a tail passes them joined with what its own tail stands for; a function
that calls itself, or a member of its group, passes on what it was given. So the bound a
function runs inside does not depend on how many functions stand between it and the closed
row the call began at. Each file label of the row is joined by itself, and each tail the
scheme quantifies beside such a label is supplied by itself.

- A tail that stands for no element of the label adds nothing: the bound is the row's own
  elements.
- A tail that stands for the whole label leaves the join no bound of that label; the
  function's own calls keep theirs (below). An `Effect` index is one row for everything composed
  at it, so a function used at `Async <FileRead | e> a` has its tail stand for that whole
  index, whatever its own callback's row is.
- The elements a caller passes are joined as a union, and are not reduced as the checker
  reduces a row: a function handed on with a callback at `"cfg/link/*"` runs inside
  `"cfg/*"` and `"cfg/link/*"`, and so admits what `cfg/link` leads to. A row the checker
  has reduced is not expanded again. Where the same callback is wrapped in a lambda, or
  the call is made at a closed row, the call's own row is `<FileRead "cfg/*" | e>`, with
  `"cfg/link/*"` joined into `"cfg/*"`, and the call is bounded by that row (below): the
  callback's read through a `cfg/link` that leads out of `cfg/` is refused.
- An interface's method is supplied like a function: a use passes what each of the
  method's tails stands for, to whichever instance's body runs, or to the default's.
- A tail no caller supplies stands for the whole label. A row variable of an instance's
  head is the case inside the instance's method bodies. A top-level value is not that
  case: its row's tail is instantiated by nothing, and its bound is the row's elements
  (below).

**Inside a function whose row has a tail, a call whose row has none runs inside the
function's own elements.** Such a call performs nothing the tail stands for, so it is the
function's own. In `withConfig`, `readFile "cfg/link/a.txt"` runs inside `"cfg/*"`, and is
refused where `cfg/link` leads out of `cfg/`, whether the callback reads nothing,
`"other/*"` or every file. The function's elements of each file label the call's row
names are entered around the call. Its arguments are evaluated first, so a callback run
to compute an argument is outside them. The function is the innermost one the call is
written in, a lambda included, at that function's own row. This is where a tail differs
from `IO` written beside the element: `<FileRead "cfg/*", IO>` has no file bound (above).

A call whose row has a tail is not told apart from the callback. `withReader path (r =>
... k line)` opens the file and runs the callback in one call, and that call runs inside
the join; so does a read written in a lambda handed to such a call, which is bounded at
the lambda's own row. A step of a `do` block after the first is such a lambda when it
or a later step runs the callback, while the first step is the function's call. A
composition is a function too: `(readIt >> k) ()` reads and runs the callback in the one
call of `readIt >> k`. And only an application is a call: a method with no parameters
performs where it is mentioned, inside the join. Given a callback that may read every file, the join is no bound,
and a read of `cfg/link/a.txt` made that way is admitted. A file call that must stay
inside `"cfg/*"` whatever the callback is, is made by a call whose row has no tail, and
the callback is run on its result.

**A row no body has is bounded where it is made.** Two expressions make one. A name's
instance does when its declared row leaves something for the use to join:

- an open tail beside a file element. `openRead : Unit -> <FileRead "cfg/link/*" | e> a`,
  used at `<FileRead "cfg/*">`, is bounded by `"cfg/*"`;
- two tails. `after : (Unit -> <e> a) -> (Unit -> <f> b) -> Unit -> <e | f> b`, given a
  function at `"cfg/*"` and one at `"cfg/link/*"`, returns a function at `"cfg/*"`;
- a named authority: `readNamed : (p : String) -> Unit -> <FileRead p> a` at an argument the
  checker knows only as `"cfg/*"`.

This holds for a method, a default and a constrained name as for any other. A composition
makes one too: `g >> h` has the join of the two rows and is bounded by it. A row that is one
tail alone needs no bound of its own, since it performs only through functions bounded at
that same row.

**A function used at another row takes that row's bound as well as its own.** The use is an
argument, a member of a container, a branch of an `if` or a `match`, a result checked
against a signature, or an annotation, and the bound is the one of the arrow the
expression ends with there, read when the scope around it closes. A constructor field typed
`Unit -> <e> a` takes its row from the `Effect` index the value is declared at, so a
function stored in `Box <FileRead "cfg/*">`, or lifted into `Async <FileRead "cfg/*"> a`,
is bounded by `"cfg/*"`. A slot that is a type variable when the function is met, as the
first parameter of `push : a -> List a -> List a` is in `push (f x) rest`, is an arrow once
`rest` settles `a`. The members of a list or array literal, and the head of a cons, are used
at the element type they are joined at. In a composition `g >> h` (and `h << g`) the result
of `g` is used at the parameter of `h`, as an argument is.

**A function stored while its row is open is bounded where it is called.** A row still open
when its scope closes is one a declaration quantifies. In `half () = Pair reader`, with
`reader : Unit -> <FileRead "cfg/link/*"> a`, the field's row is `<FileRead "cfg/link/*" |
e>`, and `reader` is stored before any caller chooses `e`. A use of `half` that makes the
value a `Pair <FileRead "cfg/*">` has no expression left to bound, so the index says which
calls the checker admits and does not by itself hold `reader` to the canonical files of
`"cfg/*"`. What holds it is the row it is called at, every closed row around that call,
`main`'s included (below), and the row it is read out at when it is then used at another.
Taken out and handed at its own row to code that calls it at a wider one, it has only that
wider bound. Write the index closed on the helper, or annotate the function before it is
stored, to bound it there.

**A call runs inside the file bound of the row it is called at**: the row of the
arrow the callee is applied at, read when the scope around the call closes. This
holds whatever the function was stored in or passed through on the way, so
`reader`, taken back out of a `Pair <FileRead "cfg/*">` and called, reaches only
what `"cfg/*"` admits, although `half` stored it before that row was known. A
tail still open at the call is one of the function around it, and the call runs
inside the row's elements joined with what that function's caller supplied for
the tail (above); where nothing was supplied the tail stands for the whole
label, and the call is held by the bounds around it. A call made while a top-level value
is forced has no such caller, so the row's atoms are all it performs and they
are its bound; a `test` or `prop` body has none either and is bounded the same
way. In a composition `g >> h` each function is called at its own arrow's row,
and a call to a member of the caller's own binding group is a call like any
other. A tail call made where an equal bound is already in force stays a tail
call.

A method written with no parameters performs its row where it is mentioned, so
the body an instance or a default gives it runs inside that row's file bound.

A bound can refuse a call and changes nothing else. In `f a b`, where `f a`
returns a bounded function, `a` and `b` are both evaluated before `f` is
applied, as they are without the bound. An annotation and a pipe are part of
the application they stand in: `(f a : T) b` and `(a |> f) b` are evaluated in
the same order. So is an operator whose method returns the function: `(f ++ g) b`
evaluates `b` before it calls `append`.

The row a top-level value is published at bounds the forcing of that value,
whether the row is declared or inferred. For `main` this is the row a manifest
reports (§7), so every file a run reaches lies within its manifest's file
elements, including through a callee whose own row has an open tail. Two shapes
of `main` need saying:

- A top-level value has no caller, so a tail its row is written with
  (`main : <FileRead "cfg/*" | e> Unit`) is instantiated by nothing. The bound
  is the row's file elements, as for the same row without the tail.
- An `Async` main performs nothing when it is forced: its driver runs it
  afterwards. The driver's call runs inside the bound that `main`'s index
  names, so a function stored at an open index by a helper
  (`Async <FileRead "cfg/*" | e> a`) is held by it.

A function already stored inside a container cannot acquire a different narrowed
file bound through covariance. For example, changing
`Option (Unit -> <FileWrite "data/link/*"> Result String Unit)` into
`Option (Unit -> <FileWrite "data/*"> Result String Unit)` is rejected with
`T-FILE-BOUND-VALUE`: no wrapper can be installed around the packed function by
changing its container's type. Annotate the function with the required bound
before packing it. Equal file authorities, pure functions, and widening an
already bounded function to a whole-domain row remain allowed.

A function's parameter is such a position too. `apply`, declared
`(Unit -> <FileRead "cfg/*"> a) -> …`, is rejected with `T-FILE-BOUND-VALUE`
where it is passed at `(Unit -> <FileRead "cfg/link/*"> a) -> …`, as it is in
`compose through apply` for `compose : (a -> b) -> (b -> c) -> a -> c`: the
callback would meet `apply`'s parameter inside `compose`, where no expression of
the program is there to wrap. Give the callback the bound it is used at where it
is written: annotate what `through` returns
(`leaf => (through leaf : Unit -> <FileRead "cfg/*"> a)`), or pass a lambda whose
parameter is annotated with the type it receives. Either is an expression that
is bound where it stands.

**Patterns.** Extending a value by an unknown suffix is the closure
`π = extend` on the domain: `π(⊤) = ⊤`, `π(s*) = s*`, and `π(e) = e*` for an
exact element `e`, pointwise on an antichain and, in a `Product`, on the
primary axis only. `π` is extensive, monotone and idempotent, so its fixed
points, the **patterns**, form a `⊔`-closed sub-lattice containing `⊤` and
the empty authority. In the text order a value within a pattern stays within
it when extended on the right: `v ∈ γ(x)` implies `v ++ w ∈ γ(x)` for a
pattern `x`, and no exact element has that property. In the path order a
pattern `d/*` admits `d` itself, which a value may spell with no `/` at its
end, so only an extension that begins with `/` stays within every pattern;
in the program order a pattern may be a name's or a directory's, and no
extension stays within both (§4). In a `Set` domain every element is exact,
so the only pattern is `⊤`.

A binder may range over the patterns of a label (§4.1, `Authority L*` and
`@L*`), and what reaches it is closed to the least pattern that holds it,
`ρ`: `ρ(x) = x` for a pattern and for `⊤`, pointwise on an antichain and, in
a `Product`, on the primary axis only. In the text and the program order the
least pattern above an exact element is the one it begins, `ρ(e) = π(e) =
e*`. In the path order `d/*` holds `d`, so the least pattern above an exact
path is the one of everything under it, `ρ(e) = e/*`: `"src"` closes to
`"src/*"`, which holds `src` and `src/a` and lies within `"src*"`, and
holds no sibling whose name begins as the path's does (`src2/a`). The pattern
is spelled from the path as written, a `..` included, so the order reads the
two alike (`"a/.."` closes to `"a/../*"`). `ρ` is extensive, monotone and
idempotent, and its fixed points are the patterns.

### 2.4 Sub-effecting (row order)

The order on rows, `φ₁ ≤ φ₂` ("`φ₁` performs no more than `φ₂`"), lifts the domain
orders pointwise and accounts for the tail:

```
⟨ ā₁ ⟩ ≤ ⟨ ā₂ ⟩   iff
    ∀ L·p₁ ∈ ā₁.  ∃ L·p₂ ∈ ā₂.  p₁ ⊑_{𝔻_L} p₂

G ⊨ φ₁ ≤ φ₂   iff   ∀ θ satisfying G. θ(φ₁) ≤ θ(φ₂)
```

The second rule extends the closed-row order to symbolic rows under declared
assumptions `G`. The mere presence of two tails is **not** a proof of containment:
`⟨e₁⟩ ≤ ⟨e₂⟩` does not hold for unrelated universal variables. In particular,
`⟨ ⟩ ≤ ⟨e⟩` and `⟨e⟩ ≤ ⟨e⟩` hold, but `⟨Stdout | e⟩ ≤ ⟨e⟩` does not.
Flexible inference variables generate ordered constraints; universal variables
are caller-chosen and cannot be solved by the body. Equality requires both
directions. Joins retain all their symbolic operands.

`≤` is the soundness order: a value of effect `φ₁` is usable where `φ₂` is
permitted iff `φ₁ ≤ φ₂`. The **direction matters for security**: `<Net "a.com/*">
≤ <Net ⊤>` (specific is usable where general is allowed) but `<Net ⊤> ≰ <Net
"a.com/*">` (a ⊤/any-host capability is *not* usable where only `a.com` is
permitted). This is precisely the gate that rejects exfiltration (§4, §5).

Each member of a label's antichain is an `L·p` in the order above: a
performed atom is within a bound when some member of the bound's antichain
covers it, or, for a Product, when each of its singletons is covered by some
member, so a tuple the bound covers only together is within it.

The **join** of two rows `φ₁ ⊔ φ₂` (used by inference, §3) is the label-wise
union, with same-label authorities united as antichains (§2.2). It is the least
row `≥` both.

---

## 3. The effect judgment and effect inference

This is the second half: **how rows are inferred and checked.** The judgment

```
Γ ⊢ e : τ ! φ
```

reads "in environment `Γ`, `e` has type `τ` and its *evaluation* may perform
`φ`." `φ` is the **immediate** effect of running `e` to a value; latent effects of
functions sit on arrows (§1) and are released by `app`.

```
            x : ∀ᾱμ̄κ̄. (τ ! φ_force) ∈ Γ        S freshens all three sorts together
(var)   ─────────────────────────────────────────────
            Γ ⊢ x : S(τ) ! S(φ_force)

            Γ ⊢ e₁ : τ₂ →^φ₀ τ ! φ₁        Γ ⊢ e₂ : τ₂ ! φ₂
(app)   ──────────────────────────────────────────────────────
            Γ ⊢ e₁ e₂ : τ ! φ₁ ⊔ φ₂ ⊔ φ₀              -- evaluate fn, evaluate arg, THEN perform latent φ₀

            Γ, x:τ₁ ⊢ e : τ₂ ! φ₀
(lam)   ──────────────────────────────────────
            Γ ⊢ (λx. e) : τ₁ →^φ₀ τ₂ ! ⟨ ⟩           -- building a closure is pure; body effect is LATENT

            Γ ⊢ e₁ : τ₁ ! φ₁     Γ, x:gen(Γ, τ₁, ⟨ ⟩) ⊢ e₂ : τ₂ ! φ₂
(let)   ────────────────────────────────────────────────────────────
            Γ ⊢ (let x = e₁ in e₂) : τ₂ ! φ₁ ⊔ φ₂

            Γ ⊢ e : τ ! φ        φ ≤ φ'
(sub)   ─────────────────────────────────                -- subsumption: weaken to a larger row
            Γ ⊢ e : τ ! φ'
```

Primitive declarations and interface signatures supply the latent rows consumed
by these same rules:

```
            p has a trusted, authority-qualified primitive signature σ
(prim)      instantiate σ using (var), then check every supplied argument using (app)

            (op : … <e> … ) a class/interface method whose signature carries an effect var
(method)    — the effect var is instantiated like any μ̄ by (var); the method's
              latent row is fixed by the instantiated signature, independent of dispatch.
```

Reading:

- **`var`/`lam`** distinguish a value from a computation producing that value.
  Looking up a strict local, a top-level value or an already-constructed function is
  pure (language-design § Top-level initialisation, I2): a non-`main` top-level
  value has an empty forcing row, so there is no initializer row to charge at a use.
  A function's latent row lives on its arrow and is released by **`app`**,
  which **unions** the function-expression's, argument's, and latent effects. This
  is what makes effects flow through ordinary application without explicit
  threading.
- **`prim`** uses the same substitution and argument checking as a source
  function. Named determining arguments relate argument authorities to the
  latent row (§4.1); a fixed literal emits that authority regardless of arguments.
  An extern has no unchecked parameter-hole exception. Its declaration must
  faithfully describe the trusted runtime operation, including every determining
  position (for example both paths of a rename).
- **`let`/`gen`** generalizes; §6 gives the generalization rule for effect
  variables and its value-restriction side condition.
- **`sub`** is the only place the row *grows* without a cause — it is how an
  annotated bound is satisfied by a more specific inferred row, and how the two
  branches of an `if` are reconciled (each subsumed to their join).

**Principal effects.** Inference is intended to compute, for every `e`, the
*least* row under `≤` (equivalently: the join of exactly the atoms `e` can
actually perform, with the most specific parameters `α` can justify). `var`
contributes the binding's forcing row; `lam` contributes nothing; `app`/`let` join;
`prim` contributes its declared instantiated row; `sub`
is applied only where a bound forces it. Strict `let` charges its RHS immediately and
binds a pure lookup. A top-level value is initialised at startup under a rowless
initializer (I2), so it binds a pure lookup too; an initializer with a non-empty row
is rejected rather than deferred to its first use.
This least-row target is relative to the chosen abstraction and declared
contracts. The host invocation protocol and its conservative treatment of
unknowns (§7) can widen the manifest further; a sound manifest need not be the
smallest description of a particular execution.

---

## 4. Parameter creation: the abstraction α

The parameter associated with a determining argument is `α(e_k)`, where the
domain-directed abstraction reads both the expression and its checked type and is a
**sound abstraction** of the authority the argument denotes. Formally, with `γ`
the concretization (the set of runtime values a domain element admits), `α`/`γ`
form a Galois connection and the soundness obligation is

```
            ⟦e_k⟧  ∈  γ(α(e_k))                     -- α OVER-approximates: the real authority is admitted
```

i.e. the parameter the type system records is **never smaller** than the authority
the code actually exercises. Over-approximation toward `⊤` is always safe; the
only unsound move is to under-approximate (claim a *narrower* authority than the
code can reach). The ideal abstraction over string-producing forms (`Unknown ⇒ ⊤`
is the safe default):

| Core form | `α` |
|---|---|
| string literal `"s"` | the singleton authority `s` (e.g. `Prefix` pattern from `s`) |
| `e₁ ++ e₂` (concatenation) | a concatenation of literals is that literal, and an operand that is exactly `""` leaves the other operand's authority. Otherwise, in `Prefix` (and a `Product`'s primary axis) the left operand's authority is **extended** by the suffix: an exact element `s` becomes `s` followed by a literal suffix, or the pattern `s*` for any other suffix, since an exact element admits only itself (§2.3); a pattern stays; an authority variable becomes its domain's top, unless it ranges over patterns, when it stays (below). A left operand read through its type at a path or a program label has no spelling of its own, and extends as "A value read through a path or a program bound" says. In `Set`, non-literal concatenation gives `⊤` |
| string interpolation `"s\{e}…"` | the `++`-chain rule, with each part `\{e}` read like `e` written directly (the prelude's `display` is the identity at `String`; under a program's own `display` the part is `⊤`): the leading literal `s` is the known prefix, extended to `s*` by the first interpolated expression |
| `let x = e₁ in …x…` | propagate `α(e₁)` to uses of `x` |
| `if c then e₁ else e₂` | `α(e₁) ⊔ α(e₂)` (join of branch authorities) |
| `match … { … ⇒ eᵢ }` | `⊔ᵢ α(eᵢ)` (join over arms); an arm whose pattern is a name binds it to the scrutinee as a `let` does |
| `r.f`, for `r` a name or a field of one | `q` where the field's type at `r`'s checked type is `τ @q`, `⊤` otherwise |
| any other value whose checked type is `τ @q` | `q`, including variables and application results |
| application result, parameter, or field without an authority qualifier; anything else | `⊤` |

**Extending an authority variable gives the domain's top.** No term names the
extension of a variable, and keeping `κ` for `p ++ x` with `p : String @κ`
would be sound only when whatever `κ` stands for is a pattern, which nothing
guarantees:
- a signature's variable, bound by an argument or a data index, admits a
  caller's exact element: `"cfg/app.toml"` would be charged for that file while
  the read reaches `cfg/app.toml<x>`;
- a flexible variable still unbound when `α` runs is solved afterwards, and
  may be solved to an exact element with no caller involved.

So `α(p ++ x)` is the top of `κ`'s domain, whatever the suffix. A body that
reads under a named argument's authority forwards the argument, or an operation
that keeps its authority; a caller that wants a path below its own element
builds it (`readUnder ("cfg/" ++ name)`) and passes it, and a constant left
operand extends as the table says. A wrapper that must extend its argument
declares the binder pattern-ranging (§4.1), or declares the label bare.

**A pattern-ranging variable extends to itself.** A binder written
`(p : String @L*)` or a parameter of kind `Authority L*` ranges over the
patterns of `L`'s domain only (§2.3), so in the text order whatever it stands
for admits every right extension of a value within it: `α(p ++ x) = κ` for
`p : String @κ` with `κ` pattern-ranging. In the path order that holds of an
`x` that begins with `/`, and in the program order of no `x` (next
paragraph). A left extension, `x ++ p`, is still the left operand's extension. The
enforcement that makes this sound is that no instantiation of `κ` is ever
an exact element (§4.1). A suffix written at the append that no pattern
admits takes a pattern, written or a variable's, to the whole domain: one that
holds a `..` component, which climbs out of any directory, and at a program
label one with a `/`, since the pattern may be a name's. The component may be
at either end of the suffix (`dir ++ "/../x"`, and `dir ++ ".."` since the
value may end in a `/`), and consecutive literal suffixes are one suffix, so
`(dir ++ "/.") ++ "./x"` holds one too. A `.` at the edge of a suffix is not
taken to close a `..` with the value's own last component:
`"a/" ++ name ++ "." ++ ext` is within `"a/*"`, and a value that itself ends
in `/.` is a spelling the pattern does not record. The rule is the same in the
text order, where it costs a row precision it did not need:
`put (key ++ "/../x")` is charged `<Store>` whole though a row of `Store`
compares text, because the appended value has one authority and may be read
where a path is taken.

**A value read through a path or a program bound has no spelling of its
own.** A qualifier that compares text states the value's text: `k : String
@"k/*"` begins with `k/`, so `k ++ x` is within `"k/*"`. A path bound states a
normal form, which many spellings have: a value within `"a/*"` may be `"a"`,
`"a/"`, `"./a"` or a path below any of them (§2.3). So for `v : String @q`
that the checker reads through its type and sees no text of (a parameter, a
top-level value, a field, a name a pattern or a `let` binds to one of these),
`α(v ++ x)` is

- `q` extended by `x` as the table says, when `x` begins with a literal `/`:
  every spelling of a path, followed by `/…`, is a path below it. `dir ++
  "/b"` is within `"a/*"` for `dir : String @FileRead "a/*"`, and `file ++
  "/y"` is `"a/x/y"` for `file : String @FileRead "a/x"`;
- otherwise the extension of what every spelling of `q` begins. An exact
  element `e` begins `e*`, a pattern `d/*` begins `d*` (the directory's name,
  with no `/`), and a pattern with a stem `d/s*` begins itself, as do `/*` and
  `./*`: a text appended to any path under a root or under the working
  directory is still under it unless it closes a `..`, which the reading of
  the text finds (below). `dir ++ "b"` is therefore within `"a*"`, which
  also admits the sibling `ab`, and not within `"a/*"`. A directory whose last
  component is `..` has no name to begin: `".." ++ x` is a name beside it and
  `"../" ++ x` a path under it, and no one pattern holds both, so `..` and
  `../*` begin the domain's top. A variable begins nothing a term names, so a
  value read through a pattern-ranging `κ` and extended by a text with no `/`
  first is the domain's top too.

At a program label a name is its own spelling, so `git ++ "k"` is `"gitk"`
for `git : String @Exec "git"`. A path is read as above and keeps the `./`
that tells a relative program from a name looked up in `PATH`: `bin/*` begins
`./bin*`. A pattern-ranging variable, which may stand for a name's pattern or
a directory's, is the domain's top under every extension.

The `/` is read where the append is written: in a literal there, or through a
name a `let` binds earlier in the same body. It is not read through a branch,
a `let` or a block written as the operand, or a top-level constant, so `dir ++
(if c then "/a" else "/b")` is written `dir ++ "/" ++ (if c then "a" else
"b")`. The result of an application is not read through its type here: `mk ()
++ "/b"` is the domain's top, and `let d = mk ()` followed by `d ++ "/b"`
extends the bound.

A literal the checker sees keeps its spelling, and `"a" ++ name` is `"a*"` as
before. The join of branches loses it where a pattern covers a branch's exact
element without covering what that element begins, as `"a/*"` covers `"a"`
in `if c then "a" else "a/" ++ name`: that join is read as a value with no
spelling, so a text appended to it follows the two rules above, every element
of the join with it, and a branch seen to stop on a `..` still closes it. The
same holds where an appended text brings an exact element under a pattern
(`"a"` beside `"a/b/*"`, followed by `"/b"`), and where a value typed in text
order is read at a path label (`String @("a" | "a/*")`). An exact element
whose extensions the pattern holds, `"cfg/default"` under `"cfg/*"`, loses
nothing.

An exact text that stops on a `..`, followed by a part the checker does not
see, is the domain's top: the part closes the `..` (below), and `"a/.." ++
name` may be `a/../x`.

An exact text that stops on a lone `.` names a directory until a name is
added to it. Where what follows may add nothing or begin with a `/` (a part
the checker does not see, or a form with such a branch), the value may be that
directory or a path under it, neither of them a name that begins with `.`, so
the text extends as its directory: `"cfg/." ++ name` is `"cfg/*"`, and
`"cfg/." ++ (if c then "" else "env")` is too. Where every continuation the
checker sees adds to the name, the pattern is the name's: `"cfg/." ++ (if c
then "env" else "npmrc")` is within `"cfg/.*"`. A form is read with the
texts and forms the same run of appends writes after it, however the appends
are grouped, so `"cfg/." ++ (if c then "local-" else "") ++ "env"` is within
`"cfg/.*"` as well. The `.` alone extends to `"./*"`, the working directory's
pattern, at a path label, and to the whole domain in the text order and at a
program label, where `".x"` is a name looked up in `PATH` and `"./x"` a file.
A left operand that a `let` binds, or that an annotation wraps, is a finished
value: `let stem = "cfg/." ++ (if c then "local-" else "")` is `"cfg/*"`
whatever is appended to `stem`.
As with `..` (below), the rule is the same in the text order, where it costs
a row precision it did not need: `put ("." ++ ext)` is charged `<Store>`
whole and `put ("k/." ++ name)` is `<Store "k/*">`, though a row of `Store`
compares text, because the appended value may be read where a path is taken.

An exact element is judged by its own text wherever the value came from, a
literal or a qualifier: with `d : String @"cfg/."`, `d ++ "./x"` and `d ++
(if c then "./x" else "y")` close a `..`, `d ++ name` extends as the
directory, and with `d : String @Exec ".."`, `d ++ name` is the whole domain.
A value passed on with nothing appended keeps its qualifier as written.
An exact element that a pattern takes in, a branch's or the label's reading of
the qualifier, is that pattern's value from then on, and still stops where its
text did: `(if c then d else "cfg/" ++ name) ++ "./x"` closes a `..`.

A value read through a pattern of a qualifier that compares text may still
end in `/.`, a spelling the pattern does not record, and `k ++ "./x"` for
such a `k` is not seen to close a `..` (below).

**An append is judged on the whole text its value shows.** The checker reads
the literal text of a value from left to right through the forms it reads a
value through: a parenthesis, an annotation, an interpolated part, another
append, a `let` or a `where` of the same body, a block, and each branch of an
`if` or a `match`. Anything else (a parameter, a function's result, a field, a
name bound outside the body) is a part of unknown text between the texts it
does see. A lambda given to a parameter whose function type returns a
`String @q` has its body judged at that result. A local function with no written
type is inferred before its use, so its result is a plain `String`: in
`map under found` with `under name = root ++ "/" ++ name` bound in a `where`, the
elements are the whole domain, and the lambda `name => root ++ "/" ++ name`
written there is within `root`. A written type on a local function annotates its
value, and the calls the function makes to itself share the one instance of that
type, so a named parameter `r` of it is one authority for all of them; the same
function at the top level has a signature, and each call there has its own. A name is read through the binding that is in scope where it is
written: `let up = up ++ "/q"` reads the definition of `up` that it hides, and
an arm that only names its scrutinee reads the scrutinee. A parameter, and a
`let` whose definition shows no text (`let d = rootOf n`), is read by its
type where no later `let` of its name stands between it and the append; a
`let` that hides a parameter (`let d = d ++ "/q"`) reads the hidden `d` as
text it does not see and with no type, so the value is the whole label. With the authority of a value it keeps where the component its text
stops in stands: at an edge, on a `.`, on a `..`, or in a name. A text
appended next is read from there, so a `..` component takes a pattern to the
whole domain whichever operands its halves stand in and whatever is between
them: `((dir ++ "/.") : String) ++ "./x"`, `let stem = dir ++ "/."` followed
by `stem ++ "./x"`, `dir ++ up` where `up` is bound to `"/../x"`,
`dir ++ (name ++ "/../../x")`, and `dir ++ "/" ++ dot ++ dot` with `dot` bound
to `"."` each do, as `dir ++ "/../x"` does. At a program label a `/` does the
same to a program name's pattern, as `prog ++ "/x"` does:
`prog ++ (if c then "/x" else "y")`. A `..` counts when a `/`, a part not
seen, or the end of the value closes it; the edge of a text beside a part not
seen is a component's edge, as it is for a written suffix, and a `.` that a
`/` does not set apart is part of a name: `stem ++ "./x"` with `stem` bound to
`dir ++ "/v1."` is within `dir`, and so is `"a/" ++ name ++ dots ++ "x"` with
`dots` bound to `".."`. A text is judged on the elements the authority has
when it is appended. An exact element takes the text into itself, where its
order reads the `..` in it: `"cfg/sub/../" ++ name` is the pattern
`"cfg/sub/../*"`. A pattern is held to the text whatever made it a pattern: a
part not seen, a branch whose pattern holds another branch's exact element, a
literal that is itself a pattern, a join too wide to keep. A right operand
seen to begin with a text extends the left operand's exact elements by that
text first, so `"a/" ++ ("b/" ++ name)` is within `"a/b/*"`; a right operand
that is a branch or a `let` is read as one part, and an exact element it
extends is held to all it shows. The reading of such a part is bounded (20,000
expressions); past the bound it is taken to show a `..` and a `/`. What the
checker does not see stays the runtime's to judge.

**A new value meets the bound declared for its parts.** A list (`[a, b]`,
`a :: rest`), an array (`[|a, b|]`), a tuple and an application, of a
constructor or of a function,
build a value nothing else holds yet, so the type it is written against gives
each part its slot, and a
part that is text with no type of its own (a literal, an append, a plain
`String`) is held to its slot as an argument is held to a parameter: under
`List (String @"cfg/*")`, `["cfg/a", "cfg/" ++ name]` is judged part by part,
each by the text it shows. A part that has a type already (`one` for
`one : String @"cfg/*"`), or none yet (a parameter no annotation types, a
method's result), keeps it, and the value's type then meets the declared one as
any value's does. Only a part that builds a value itself is read against its
slot; a lambda is read as it is anywhere, so `[p => len p, plainLen]` is a list
of `String -> Int` that meets `List (String @"cfg/*" -> Int)`, and a lambda
that returns a literal (`[_ => "cfg/a"]` at `List (Int -> String @"cfg/*")`)
returns a plain `String`. Where the bound of a slot is still being inferred
(`pairUp one ["etc/x"]` for `pairUp : a -> List a -> List a`), a literal adds
its text to it, as a literal passed directly does.

A container literal (`Map { 1 => "cfg/x" }`, `Set { … }`, a user type's
`Name { … }`) builds a new value too. Its entries are stored at the type the
container's `FromEntries` instance gives them, so where the type it is written
against writes a bound or has a function in a slot, and the container has one
such instance, that instance
is taken before the entries are read (`DICT-SEMANTICS.md` §3, "At a container
literal"), and each entry meets its slot as a member of a list does: under
`Map Int (String @"cfg/*")`, `Map { 1 => "cfg/x" }` is accepted and
`Map { 1 => "etc/x" }` is refused at the entry. A slot that is a function
is met the same way: under `Map Int (String -> <Stdout> Unit)`, an entry of
type `String -> Unit` is stored at the slot's type, and one that reads a file
is refused at the entry. An array's element is no covariant slot, so what its
members join at flows into the declared element type where the literal is
written, and the array has the declared type: `[|quiet|]` is an
`Array (String -> <Stdout> Unit)` there. Where two of the container's
`FromEntries` instances can still answer, neither is taken, and the entries
are read first, as parts with a type of their own.

The type a new value is written against is a signature's result, an
annotation, a field's type, the parameter it is passed to, and the type of the
`if`, `match`, `let` or block it ends. A value that exists already is judged by
the type it has: `let xs = ["cfg/a"]` followed by `takes xs` passes a
`List String`, and an operator's result (`xs ++ ["cfg/a"]`, `f >> g`) is the
operator's, so each is the whole domain at a bound. The same holds where the
slot is not written at the value: a record literal whose field has the record's
type parameter (`Rec { x = "cfg/a" }` at `Rec (String @"cfg/*")`). Name the
bounded value first (`a : String @"cfg/*"`, `a = "cfg/a"`) to use it there.

An application is read the same way whatever its head. Against
`List (String @"cfg/*")`, `singleton "cfg/a"` gives the parameter `a` of
`singleton : a -> List a` its slot before the argument is read, so the literal
is held to the bound by its own text and the function is used at that type; a
function applied to fewer arguments than it takes is matched by what it still
returns. A lambda passed for a parameter that is a function returns at the slot
too (`map (_ => "cfg/a") xs`); its own parameters stay the function's to type.
`x |> f` is `f x`, and a `do` block is the chain of binds it lowers to, so its
last expression is read against the type the block is written against.

A constructor's argument is written against its field's type, with each
parameter of the built type at what the type the value is written against gives
it: `Listed ["cfg/a"] "cfg/b"` at `Listed (String @"cfg/*")`, for
`data Listed a = Listed (List a) a`, reads the list at
`List (String @"cfg/*")`, whichever field comes first. Where nothing written
names an index, the literal fixes it: with
`data QO (p : Authority FileRead) = QO (List (String @p))`, an unsigned
`QO ["cfg/a"]` is a `QO "cfg/a"`. An index is invariant, so that value and
`QO ["etc/a"]` share no list and no `if`; give each the type that holds both
(`a : QO *`).

**The ⊤-fallback *is* the no-exfiltration guarantee.** A URL/path that is computed
(a function result, a runtime input, an un-analyzable expression) abstracts to
`⊤`, and `<L·⊤> ≰ <L·"pinned/*">` by §2.4 — so a module pinned to a specific host
**cannot** satisfy its bound with a runtime-chosen destination; it is *rejected at
type-check*. "No exfiltration to an attacker-chosen target" is literal-lifting
doing its job, not a separate check.

**Precision is a parameter of α, soundness is not.** The table above is the
*idealized* abstraction, including let/`if`/`match` propagation and the join over
branches. A weaker α (e.g. one that only recognizes a literal in argument
position and abstracts everything else to `⊤`) is **still sound** — it merely
*over-rejects* (a program the ideal would accept is refused because its authority
needlessly widened to `⊤`). Two precision levels are worth naming:

- **Intraprocedural** (the practical instance): authority is tracked within one
  function body; a value threaded through a *helper* collapses to `⊤` at the call
  boundary (`f ē ⇒ ⊤`). Sound, decidable, cheap.
- **Signature-indexed**: named authority relationships and qualified fields retain
  precision across calls (§4.1). This is rank-1 parametric indexing, not arbitrary
  dependent types, runtime singleton types, or interprocedural execution.

Because both are sound, the choice of α-precision is an engineering dial, **not** a
correctness question. The audit measures the implemented α against the idealized
table; every shortfall is a *completeness* (over-rejection) gap, never a soundness
hole.

---

### 4.1 Named authorities, fields and scoped constraints

The parameter forms are a literal, a named authority, or a bare label meaning
top. The quoted underscore is not a form: the parser rejects it in every
declaration, source or extern, naming the named-arrow replacement.

A named arrow argument `(path : String) -> <FileRead path> String` binds a fresh
authority `κ` scoped over the result type. Elaboration qualifies that argument
as `String @κ` and records `FileRead · κ` on the arrow. The relationship is to
the argument's position and resolved binder identity, not the spelling of the
definition's pattern or the name of the called function. Pattern names may differ
from signature binders. Partial applications retain the instantiated relationship.
Binders are lexical and signature-local: an atom or qualifier may name only a
binder written to its left in the same signature (`R-UNBOUND-AUTHORITY`), and a
named argument is well-formed only immediately left of an arrow
(`R-MISPLACED-AUTHORITY-BINDER`). Inside a body, `α` reads a name by its
binding: a match arm, a let pattern or a local definition that rebinds a name
shadows every outer let and every outer checked type of that name (an arm that
merely renames the scrutinee reads the scrutinee), and a let's right-hand side
is read in the scope it was bound in, never against a later rebinding. A binder must have type `String`
(`T-AUTHORITY-BINDER`) and serves labels of one domain (`T-AUTHORITY-DOMAIN`).
A qualifier is written with a spaced `@`: `String @p`. It is written on
`String`, or on a type variable that a use gives `String`, and on no other
type (`T-AUTHORITY-BINDER`): a bound holds a text, so `List String @p`, which
would bound the list, is refused, and the texts of a list are bounded as
`List (String @p)`. A joined qualifier
`String @(a | b)` is bounded by the join `a ⊔ b`: a value within either
authority, the type of a branch that returns one of two named arguments. Its
names must be binders of one domain (`T-AUTHORITY-DOMAIN`). A qualifier or an
index may also write literals, `String @("a.com/*" | p)`,
`Socket ("a.com/x" | "b.com/y")`, the spelling a set renders as (§2.2).
A literal in a qualifier is an element of its names' domain. When the
qualifier names none, the literal's shape gives the domain: a string is a
Prefix pattern and a set is a Set element. Such a string pattern is text. It may
be read at a label whose authorities are paths as well as at one whose are text,
so a value lies within it only when it does in both orders:
`"/usr/bin/../sbin/x"` is not within `"/usr/bin/*"`. Writing a label whose
authorities are text changes nothing here: `String @Store "cfg/*"` and
`String @"cfg/*"` are one type, whose value a function that reads a file at
`"cfg/*"` may take, so `"cfg/../x"` is refused in it, though the row
`<Store "cfg/*">`, which is compared as text alone, holds
`<Store "cfg/../x">`. The refusal says that the value may be used where a path
is taken, and says nothing of a directory or a link, since the program has
named no path. The same holds of every
value in a text bound, whoever wrote the bound: an inferred one (a join keeps
`"a/../x"` beside the `"a/*"` that begins it and does not hold it as a path),
one a variable was solved to, one that holds a variable beside its text
(`String @(p | "a/*")` holds `"a/../x"` only where `p` does), and the index of
a text label's type (`Db "a/*"` for
`data Db (p : Authority Store) = Db (String @p)` does not hold `Db "a/../x"`,
and is not the index `Db ("a/*" | "a/../x")`, for the checker and for the
match of an instance head or a given alike). The
pattern `"*"` is the largest of its domain and not the whole domain: it holds
every text but the empty one, in each order (§2.3), so a plain `String`, which
may be empty, is refused at `String @Store "*"` and a call of it at
`<Store "*">`. The type for a value of any authority is `String`, the row is
the label bare, and the index is `*` with no quotes. A pattern-ranging variable
(`d : String @Store*`) is solved to the least pattern that holds its values in
both orders, which for `"k/x/.."` is the whole label (`"k/../x"` has one,
`"k/../x*"`, written with the same `..`). The row then prints the
label bare, so `check` says which text widened it and why
(`W-AUTHORITY-WHOLE-LABEL`): at the text, in a binding with no signature or a
test's body, and in the help of a refusal of the whole label, as for a text
authority not known where it is used (below). It is said only where a
pattern-ranging variable took the text. A refusal is offered it as a
possible cause, by the label the variable's binder writes in its domain
(`d : String @Store*`): a row that uses the variable at another label is not
offered it, and where the binder writes no label, or two modules declare
labels of one name, any label of the order is. A `..` in an append with a
part that is not a literal, or in an interpolated part, widens the same way
and is not named. A row of a text label is
not a value and compares text alone (§2.3), wherever two rows are compared:
in a function type, under an instance's repeated variable or a given, and as
an index (`Act <Store "a/*", Store "a/../x">` is `Act <Store "a/*">`). A label
before the literal
reads it in that label's domain, as the label's own atom would:
`String @FileRead "cfg/*"` is bounded by the path authority `<FileRead "cfg/*">`
names, and `String @Exec "git"` by the program name. The label must take a
parameter (`T-EFFECT-PARAM`), and the terms of one qualifier,
`@(FileRead "a/*" | FileRead "b/*")`, are of one domain. Two labels of one
order name one authority, so `@FileWrite "cfg/*"` is `@FileRead "cfg/*"`, and
an inferred type renders a path under `FileRead` and a program name under
`Exec`, or under another label in scope of that domain where the module declares
its own of that name. A Product's element narrowed on its primary axis alone is
rendered under a label of its schema, `String @Web "a.com/*"`. Axes need a binder to name their
label, since only a label declares a Product's axes and which is primary.

Each authority has exactly one domain. A binder's domain has four sources: a
domain written on the binder, `(dir : String @Store)`, which names the label
whose domain the binder's authority is drawn from (for a Product label, its
primary axis, the one a string lifts into) and charges nothing; a bound written
on the binder (below), whose literals are read in one domain; an atom that
names the binder; and an index slot that names it. The written domain belongs
to the binder, not to the argument's type: the argument is still checked as
`String @κ`, never as a value qualified by the label. So
`(dir : String @Store) -> String @dir` is a pure helper whose result carries
its argument's authority, and a binder with a written domain may still be named
by atoms and indices of that domain. A binder used by two Prefix labels of
one order (§2.3: paths, program names, or text) shares a variable; sources of
incompatible domains are ill-formed (`T-AUTHORITY-DOMAIN`), and two Prefix
labels of different orders are incompatible: `"a/*"` admits `.//a/x` as a path
and `a/../x` as text, so an authority admitted in one order says nothing in the
other. `(p : Authority FileRead)` cannot index `<Store p>`, nor
`(p : String @Store)` a `<FileRead p>`. A value whose qualifier is a path or a
program authority, passed where a text label reads it, is charged at that
label's whole domain; a text qualifier passed to a path label is read in the
path order, and the runtime compares the real path. At a program label a text
element is read as written when it is exact or has a `/` before its `*`; a
pattern with no `/` holds paths as well as names (`"usr*"` holds `usr/x`,
which the program-name pattern `usr*` does not admit), so it is that label's
whole domain, and `String @Exec "usr*"` is the bound that names programs. The
same holds wherever
the two meet. An element of one order lies within no element of another, at
the top of a type and under a type constructor alike, so a path authority is
not within the text bound `String @"a/*"` and the bound that holds it names
its label, `String @FileRead "a/*"`. A variable stands for an authority of its
own domain's order. Solved from a written text bound in a path or a program
domain, it is that bound read in the domain's order. Solved from anything else
of another order it is its domain's top: a path or a program authority, and a
variable of any other order, a text one included, since a term that kept the
variable would change its order once the variable was solved. The same holds
between domains: solved from a term of another domain (a Set's element or
variable at a Prefix label, a Product's tuple at another schema), a variable
is its own domain's top, and variables of two domains that an equation makes
equal each take their own top. So two functions that name their argument at
labels of two domains (`st : (p : String) -> <Store p> Unit` over a Prefix,
`vr : (n : String) -> <Var n> Unit` over a Set) have a common type only with a
label left whole: `if b then st else vr` is `String -> <Store, Var> Unit`. So a function
that moves a value from a text-indexed type into a path-indexed one keeps a
bound only where its signature writes the bound out
(`asDir : Key "a/*" -> Dir "a/*"`); inferred, its result is `Dir *`. A
value of a text-indexed type passed to a path label where its index is not yet
solved (inside a local function), or is never solved (an element of `[]`), is
likewise that label's whole domain. `check`
says so at the value (`W-AUTHORITY-WHOLE-LABEL`) in a binding with no
signature, whose inferred type is the only other place the lost bound shows,
and in the body of a test or a property, which has no type to show it; a
signed binding and a method are checked against a written row, which holds the
label whole or refuses the body. The same is said where an element type makes
the two one (`each wr (map path ds)`). A refusal of a whole path or program
label names the binding and the line of such a reading in its module, one in
the refused binding first and otherwise the earliest in a binding with no
written type, since a refusal is printed without the warnings: the reading may
not be where the refused row comes from, and the help says so. Neither is said
for a path authority that reaches a text label, for a text one that a path
authority reached first (a cell assigned both), for a text interpolated into a
path, nor for a reading in another module: each is whole in the same way. An
annotation that is the argument itself, or the right-hand side of the `let`
that names it, states the bound again: `wr (p : String @"a/x")` is held to the
value as text and read at the label as written. Two
indices of different orders are never equal (`T-AUTHORITY-DOMAIN`), and
neither are two written qualifiers in an invariant slot, since a `Ref` would
otherwise be written at one and read at the other.
Ill-formed in the same way is a qualifier naming a named argument that none
of the three sources gives a domain (`(a : String) -> String @a`): nothing
says which domain `a` is an element of, so the qualifier would bound nothing.
A type alias's right-hand side is held to the same rules for the qualifiers it writes,
where it is declared.
An alias applied to its arguments means its right-hand side with each argument
in its parameter's place, wherever a type is written, an interface method's
type and an impl's head included. The argument of an `Authority L` parameter
is read in `L` wherever the right-hand side names the parameter, in a row, an
index or a qualifier: over `type Reads (p : Authority FileRead) = String @p`,
`Reads "cfg/*"` is `String @FileRead "cfg/*"`. The argument is judged once, as
the parameter's own slot, `Authority L` or `Authority L*`, judges it, and the
same in an interface method's type, an impl's head, a `requires` and a context
as in a function's signature. So is the argument of a parameter that the
right-hand side never names. A parameter is never read as an argument that the
signature names, whatever the two are called.
A written domain needs a `String` binder (`T-AUTHORITY-BINDER`) and a label
whose domain has elements (`T-EFFECT-PARAM` for an atomic label). Product
domains retain their declared axis schema, `effect L Product (Host : Prefix,
Method : Set)`: the axes are declared in order and the first is the primary
axis an unqualified string argument or a bare written literal lifts into; a
written product may name only declared axes; a Product declared without axes
is ill-formed. Missing axes mean top. Every element of a Product domain
carries the schema, whether it is read off the label, a variable, or a
constant a signature writes, so the domain is the schema itself: two Product
labels are one domain only when they declare the same axes (the same names,
of the same domains) in the same order. A written product names each axis
at most once. Domain mismatches are errors, never proofs of containment.

Any axis of a written product may name a binder, `<Http Host=host
Method=method>`, under the rules a whole parameter's binder obeys (to the left
in the same signature, a `String`, one domain), where the binder's domain is
that axis's sub-domain, not the label's: `host` is a Prefix element and
`method` a Set element. The atom's authority is then one tuple whose axes are
terms, each a term of its axis's domain; an axis it leaves out is that axis's
top. An argument is abstracted in the domain of the axis it determines, so a
runtime method is the Method axis's top and a host passed as the method is a
Set member named by the host. A tuple lies within another when each axis does,
and an obligation `lo ⊑ (h, m)` is the pair `lo|Host ⊑ h`, `lo|Method ⊑ m` of
its projections, which is exact because a tuple of terms denotes a product of
sets. A term with no projection, a variable of the whole Product domain, keeps
the obligation whole, where it is not proven; so is a tuple holding a variable
that several elements of a set cover only together. Extending a binder an axis
names (`host ++ x`) gives that axis's top, whether or not the axis is primary,
as extending any authority variable does (§4).
Only an atom's axes take a binder; an axis in a qualifier or an index is a
literal.

At a call, instantiation freshens all quantified variables with one substitution.
Checking an argument against `τ @κ` checks its underlying type and generates
`α_𝔻(argument) ⊑ κ`, where `α` reads the argument's syntax first (a literal, a
`++` whose left operand is justified in a prefix-shaped domain and extended by
the suffix, a same-body
`let`, a branch join) and otherwise the argument's checked type: the qualifier
of a `τ @q` when `q` is an element of the domain, else the domain's top (a
qualifier of another domain, such as another schema's Product, bounds
nothing here). An argument whose type nothing has fixed yet (a parameter no
annotation types, what is read out of a cell or a field whose type is still
open) has no qualifier to read and is not text either: it takes the type
`τ @κ′` for a fresh flexible `κ′`, and the judgment is `κ′ ⊑ κ`. So in
`p => load p` the parameter has the type `load` declares, at an authority of
its own that whatever is later passed for `p` bounds below, as `load` alone
would; an unsigned binding generalises that authority with its bound
(`measure p = size p` is `(a : String @"cfg/*") -> Int`), and each use
is held to it. A binding the value restriction keeps from generalising (a
partial application, a composition, a cell, a function that reads a module's
cell) keeps that authority as one variable; an exported one whose variable
nothing in its module determines is refused as any other is
(`T-EXPORT-UNSOLVED-AUTHORITY`), in the lambda form (`app (p => load p)`) as in
the point-free one (`app load`), and a signature names the authority. Two orders
still matter. A value that first meets plain text (a literal stored in the same
cell, a use at a plain `String` parameter) is a plain `String` from then on,
and the whole domain at a bound. And the argument of a pipe is read before the
function it is passed to unless a declared type gives it a slot, so
`["cfg/a"] |> map (p => load p)` reads the list as text where
`map (p => load p) ["cfg/a"]` does not. The same judgment
checks every expression that flows into a
declared qualified type: a signed binding's body against its declared result
(a value binding's against its whole signature, `v : String @"cfg/*"`), a
lambda or method body against the arrow it is checked against, and an
annotated expression against its annotation. The expression then has the
declared type, so a use of the binding reads the declared qualifier, never the
body's abstraction. Where the expression is a lambda, the written arrow is known
before its body is judged: its parameters have the arrow's parameter types and its
body flows into the arrow's result, one arrow after another. So `q => load q` is a
`(p : String) →^<Store p> Int` wherever it is written against that type: as a signed
binding's body, as the body of a method's clause or default, as a supplied field,
under an annotation, and as a branch of an `if`, an arm of a `match` or the last
expression of a block or `let` that is itself written against that type. A flexible `κ` accumulates lower bounds by
symbolic join, subject to its upper bounds; the scope that owns it takes the
least solution, variables bounded by each other collapsing to one representative
first. A pattern-ranging `κ` takes the least solution among patterns, `ρ` of
the join (§2.3), and one pattern-ranging member makes the whole class
pattern-ranging. A variable the owning scope decides that nothing bounds below (no
value ever reaches it: an unused partial application, a callback over an
empty list) takes the least solution of all, the empty authority `⊥`, which
every bound admits. It prints as the empty set, `{}` (`Dir {}`,
`<FileRead {}>`, the label kept), and has no written form: nothing a program
states needs it, and a signature names the authority a value is meant for. A
host boundary renders it conservatively (a manifest charges the label). A
variable a binding's type mentions is not decided this way inside a binding
group: its scheme may quantify it, and each use supplies it. The module root
decides every variable left, a monomorphic top-level binding's included, as
the least solution over the module's own uses. It does so once, when every
binding and every `impl`, default, `prop` and `test` body of the module has
been read, so no use is too late to count; a binding the module keeps
private takes `⊥` for an authority nothing in the module bounds below. An
EXPORTED binding whose type holds such an authority is refused
(`T-EXPORT-UNSOLVED-AUTHORITY`): the value restriction keeps it from being
generalized, an importer cannot supply the authority later, and any solution
the module chose alone would be a guess. A signature, or a use in the module,
determines it. A use determines it only by what it holds: a write whose own
authority nothing bounds below (`cell := []` read out of an empty `Dir`, a
private cell nothing was ever written to) is `⊥` by the rule above, and an
exported binding bounded below by such writes alone is as undetermined as one
with no write, so it is refused where it is declared and not solved to `⊥`
for an importer to be refused against. An upper bound that is a join (`q₁ ⊔ κ`, the bound a joined qualifier
writes) with one flexible member, every other one written or universal, bounds that
member below by the operands of the lower side the others do not cover: a value in
`"b.com/x"` at `String @(p | q)`, `p` written `"a.com/*"`, gives `"b.com/x" ⊑ q`. With
two flexible members it has no single least solution, and no member is chosen for it:
the obligation is decided once the members are known, so such a value is built
against written or otherwise determined indices. Where that member also lies above an
authority the binding quantifies, its joined bounds are not solved: they are
obligations on the quantified authority, and the scheme keeps them. A solution
for a variable older than a match arm or a
clause that opened an existential names the opened authority as its domain's
top, as an inferred row publishes it: the opened authority cannot leave the
arm through the solve. The solution of a row variable older than the arm does the same with an
atom at the opened authority, wherever the row stands, in the type of a function or of a
closure a `let` names (`test/dict_fixtures/opened-row-of-let.mdk`,
`test/dict_fixtures/opened-row-of-let-rejected.mdk`). Only a solution widens, since it
answers inclusions, which a greater term answers too. An equation (an index position, or a
variable the arm's value type itself names) has no such slack and is the escape of the
scoping rule below (`T-AUTHORITY-ESCAPE`). An obligation over a variable no binding owns — a value binding kept
monomorphic by the value restriction — is decided once over every use in the
module. An unresolved constraint remains an obligation; it is not successful
coverage. At a definition, universally bound `κ` is rigid: an unrelated literal
cannot establish `literal ⊑ κ`, and an obligation naming a variable the
schemes of the group being closed generalize is decided there, as a residual
or a failure, never handed to an enclosing scope: outside the group the
binder means nothing, and the enclosing scope would solve it as a flexible
variable. An obligation that names a universal of the declaration being
closed (a signed binding's, a method's or a default's), or an authority one
of its patterns opened, beside a variable of an enclosing scope leaves the
declaration without it. It has to hold for every authority the universal can
stand for, so its lower side reads the universal as its domain's top and its
upper side reads it as `⊥`; a member of the lower side the upper side already
holds is left out first, so `κ ⊔ p ⊑ p` asks `κ ⊑ ⊥`. A signed function that
writes a caller's `String @p` into a module-level cell therefore makes the cell
the whole domain, and one that returns the cell's content at `String @p` asks
the cell to hold nothing. A failure names the obligation as it was written.
An obligation naming an enclosing function's universal moves to that
function's scope with the rest. An honest wrapper may forward the argument or
perform a domain-preserving operation on it. Publication quantifies an authority
variable only where the published type gives a caller a way to supply it, a
qualified argument slot; a variable occurring only in rows has no source and
publishes as the domain's top.

Symbolic joins flatten and deduplicate identities without replacing variables
by top. `q₁ ⊔ q₂ ⊑ q` requires both operands to be covered; `q ⊑ q` and
`q ⊑ q ⊔ q'` hold. Concrete operands use the domain algebra. Residual constraints
must travel with a generalized scheme, sharing its substitution; no residual
may refer to a rigid variable outside its scope.

**Residual schemes.** An unsigned binding that generalizes keeps, as its
scheme's context `C` (§6), every obligation it cannot prove between the
authorities it quantifies and constants: `subIn h (Dir p) = sub h p`, with
`sub : Dir d -> String @d -> Dir d`, is `(a <= d) => Dir d -> Dir a -> Dir d`,
and `inCfg (Dir p) = sub cfg p` is `(d <= "cfg/*") => Dir d -> Dir "cfg/*"`.
The quantified authorities are those publication keeps, the ones an argument
supplies. Each use instantiates the context with the occurrence's one
substitution and owes the instances as ordinary obligations of the using
scope, which may prove them, keep them for its own scheme, or refuse them: a
failure names the binding whose inferred type carried the relation. An
obligation stays a residual when its constraint component (the local
authorities it is linked to by shared obligations) relates the publishing
members' quantified authorities to constants and to authorities outside the binding's
scope, an enclosing variable or universal or a monomorphic sibling's cell,
which the residual names as it stands, as a scheme names its environment. An
outside authority links nothing: two members may each owe a relation to one
monomorphic cell, and each keeps its own residual over it: a local helper that uses a captured handle,
`let inner (Dir p) = sub h p`, keeps `p <= d_h` and each use of `inner`
owes it. A component that reaches a local variable the binding does not quantify
is decided in the group. Variables bounded by each other are one variable before this
is asked. Sharing a residual among recursive members is permitted
when there is a mention-closed set of members: every member in the set mentions
and quantifies every local variable of the component, and no member outside it
mentions any. Attach the complete residual to each member, instantiated by that
member's own scheme substitution. Variables that are distinct but related only
by an obligation cannot be shared through a scheme that cannot name both; a
partial residual is not permitted. A member reaching an authority only through
its row publishes it as top under the publication rule above, which can make
the residual unprovable. A component bounded below by top likewise has no
remaining freedom and is solved to it.

`componentKeepers` (`compiler/types/effect_solver.mdk`) finds the set: the members
that mention any variable of the component, kept only when each of them quantifies
all of its local variables
(`test/effect_param_fixtures/recursive_group_shared_relation.mdk`).

A binding the value restriction keeps monomorphic
has no context: the authorities of its type belong to the enclosing scope,
which bounds them at its uses (`let p = subIn cfg` then `p app`). A
residual renders in the context beside the class constraints, `(Num n, p <=
d) =>`, a join as `p <= (a | b)`; one the solver has since proved (an upper
bound solved to the top) is not printed. A residual that bounds one binder by
a term with no variable renders on the binder's named argument instead,
`(p : String @FileRead "cfg/*")`, and of a text bound and its path reading
(above) the text alone is printed, since a use is held to both.

**A binder may write its bound.** `(p : String @FileRead "cfg/*") -> String @p`
is the scheme `∀κ. κ ⊑ "cfg/*" ⇒ String @κ → String @κ`, the one an unsigned
`g x = if only x == 1 then x else x` is inferred at when `only` takes a
`String @FileRead "cfg/*"`. The bound is a qualifier of literals alone on the
`String` of a named argument that an atom, a qualifier or an index of the
signature names; an argument nothing names binds no authority, and its type is
the bounded text as written. The body is judged with the relation as an
assumption: `κ ⊑ q` holds where `q` holds `κ` itself or holds the bound, which
is what a parameter of type `String @"cfg/*"` proves of its own value. A use
is held to the relation as it is to an inferred residual, through the scheme's
substitution, so an importer and a use through an unsigned wrapper are held
alike. A method's binder keeps its bound in every impl and default body and
at every use. Where nothing declares the variable the bound is an obligation
and no assumption: an annotation's binder is a variable inference solves, and
so is the binder of a signed binding the value restriction keeps at one type.

**A local function is held to the type it is written under.** In
`let g : T = x => e`, and in a member of a local group written so, a binder of `T`
and a row variable of its result stand for what the caller of `g` chooses, as a
signature's do. When the scope of `g` closes, a relation that bounds such a binder
from below (`"out" ⊑ r`), a binder inferred as its label's whole domain, and a
label performed inside such a row variable are refused at `g`. A relation that
bounds the binder from above stays a residual and is asked at each use, and a row
variable that meets one of the enclosing declaration's is that declaration's. The calls `g` makes to itself share one
instance of its type, so a local function that calls itself with another value of a
binder its type names is refused, and is written at the top level. An annotation on
any other expression is a use, whose rows and authorities are chosen there (§5.1).
A binder that writes its domain (`@Store*`) cannot also write a bound, since a
type takes one `@`, and such a binder's bound, where one is inferred, stays in
the context.

There is no written syntax for any other residual
yet, so a signature cannot state one: an unsigned binding can be more general
than any signature for it, and a signature that quantifies two authorities
independently still refuses a body that relates them.

Every authority-index introduction must have a proof source: a qualified
argument or field, a retained constructor constraint, a generative existential,
or an explicitly trusted FFI operation. An opaque `Handle κ` may store only a
raw handle when its controlled constructor establishes κ; an unrestricted
constructor cannot invent κ. A constructor with type
`∀κ. String @κ -> Handle κ` must check the stored value against that qualifier.
Matching a `Handle q` recovers `String @q` only for a field actually declared
with that qualifier. An ordinary `String` field remains unqualified.

The surface (ratified 2026-09-25) is a data parameter of kind `Authority L`,
`data Handle (p : Authority FileRead) = Handle (String @p)`: the label selects
a declared domain rather than creating a new runtime type, and the parameter may
appear in that declaration's fields as a qualifier (`String @p`), an atom's
parameter (`Unit -> <FileRead p> String`) or an index of another type
(`Other p`). A constructor is a proof source when some field of it carries the
parameter, because applying it checks each argument against the instantiated
field type by the directed judgment; such a constructor may be applied wherever
it is visible. A constructor none of whose fields carries the parameter is a
phantom index: applying it proves nothing, so it is a proof source only in its
declaring module, trusted as an extern's row is, and a `public export data`
with an `Authority` parameter must carry it in every constructor
(`T-AUTHORITY-PHANTOM-EXPORT`); `export data` is the raw-handle shape. Record
construction and update flow each supplied field into the declared field type
as an argument (`α(value) ⊑ q`), a field read yields the declared type
verbatim, and a record pattern binds the declared type whether punned or
explicit. Matching recovers exactly the declared field types under the
scrutinee's index substitution, flowing directed and never through undirected
unification; it never refines the index.

*Carrying* is decided by the field's type, not by mention. A field carries
the parameter `p` when every value of the field's type holds a value at `p`'s
authority: a qualifier (`String @p`), a tuple with a carrying component, or an
index `H … p …` of a head whose every constructor carries that parameter
(`Handle p`, by `Handle`'s own constructors; through a type parameter,
`Box (Handle p)` when `Box`'s constructor holds its parameter). `List (Handle p)`
mentions `p` and carries nothing, since `[]` inhabits it at every index; an
arrow `Unit -> <FileRead p> Unit` carries nothing, since an idle closure
inhabits it. A head whose constructors an importer cannot apply (`export data`,
a private head) is trusted, since only its declaring module builds a value of
it; a builtin container (`List`, `Array`) carries nothing. Recursion through
a head assumes the head carries: a finite value bottoms out in a carrying
constructor, or the type is empty. So `public export data Tok (p : Authority
FileRead) = Tok Int (List (Handle p))` is refused as a phantom export, and a
carrying head is applied anywhere and proves its index through the ordinary
argument route, in any order of inference. Three further consequences: a
field read outside a pattern of a field under an existential binder recovers
the domain's top for that binder, since a read cannot open it, and is refused
(`T-AUTHORITY-EXISTENTIAL-SCOPE`) where the field's type does not only produce
the binder: in `look : String @p -> <Env p> String`, or under an index, the top
would admit an argument the value never did, so such a field is reached by a
pattern; an update of
such a record replaces every field that mentions the binder or none of them,
since one binder cannot name two values at different authorities (a record's
own authority parameter follows the same reasoning: an update that replaces
every field that mentions it has the index the new values give it,
`{ base | root = "b/y" } : H "b/y"` for `base : H "a/x"`, and any other update
keeps the base's index and holds the new values to it); and an
unsigned binding whose authority variable occurs in no argument position of
its type publishes the top for it (`mkRaw = Raw` is `Int -> Raw *`), while a
written signature publishes as written.
(`mkRaw = Raw` is
`Int -> Raw *`), so a forwarder cannot republish a phantom constructor.

**Pattern-ranging binders.** A `*` after the label makes a binder range over
the patterns of the label's domain (§2.3) instead of the whole domain: a data
parameter or an existential binder of kind `Authority L*`,
`data DataDir (d : Authority FileWrite*) = DataDir (String @d)`, and a named
argument whose written domain is `@L*`, `(dir : String @FileWrite*)`. A body
may then extend a value within the binder and stay within it (§4), at a path
label by a text that begins with `/`: `writeBlock (DataDir root) cid bytes =
writeFileBytes (root ++ "/blocks/" ++ cid) bytes` is charged `FileWrite d`. The label's domain must have
patterns other than `⊤`: `Prefix`, or a `Product` whose primary axis is
`Prefix`; a `Set` label or a `Product` whose primary axis is `Set` is refused
at the declaration (`T-AUTHORITY-PATTERN`). A bare signature variable that
nothing writes a range for (`writeBlock : DataDir d -> …`) inherits its
slots' range, the meet across them: a pattern slot anywhere makes it
pattern-ranging. A written binder keeps its own range, so an ordinary binder
in a pattern slot, `(dir : String @FileWrite) -> DataDir dir`, a head
parameter `(p : Authority FileWrite)` in a field `DataDir p`, or an ordinary
existential wrapping one, is refused (`T-AUTHORITY-PATTERN`, naming
`@FileWrite*`); a pattern-ranging binder may fill an ordinary slot, since a
pattern is an element. A written term in a pattern slot must be a pattern: a
`*`-ending literal, `*`, a pattern-ranging binder or a join of these;
`DataDir "data/app.db"` is refused (`T-AUTHORITY-PATTERN`). An exact element
that reaches a pattern-ranging binder as a value is closed to the least
pattern that holds it (`ρ`, §2.3). At a label that compares text that is the
pattern it begins: `under "cfg/app"` with `under : (k : String @Store*) -> …`
is charged `"cfg/app*"`. At a path label it is the pattern of everything
under the path: `DataDir "data"` is a `DataDir "data/*"`, as `DataDir
"data/"` is, and `writeUnder "data/app.db"` with `writeUnder : (p : String
@FileWrite*) -> …` is charged `"data/app.db/*"`, the file itself and nothing
beside it. So a caller bounded by the exact element is refused, and a
program that needs the siblings of a path, as one whose foreign library
writes a `-journal` beside a database does, declares a pattern that holds
them, `"data/app.db*"`, which holds the closure too. The closure is the
index a value takes, and an index is invariant: a `DataDir` made from
`"data"` is a `DataDir "data/*"` and not a `DataDir "data*"`. The path is
the directory of the pattern, so at run time a path that is a link to a
directory is followed, as the directory of a written pattern is (§2.3). A
path that is a link to a file is not admitted by the pattern, and a link
below the path that leads out is refused. An
index equality that would equate a pattern-ranging index with an exact
element, or with a rigid binder over the whole domain, is refused
(`T-AUTHORITY-PATTERN`). Instantiation keeps the range, and only an
instantiation reaches a program's manifest: a server built on `DataDir
"data/*"` is granted `FileWrite = "data/*"`. At run time the grant is
forwarded through the variable as any authority's is (§8); an opened
pattern existential grants the whole domain, as any opened authority does.

An `Authority`-kinded type-argument slot takes an authority term, kind-directed
as an `Effect` slot takes a row: a named argument's name (`open : (path :
String) -> <FileRead path> Handle path`), a bare lowercase name, which is a
universally quantified authority variable of the signature binding for
everything to its right exactly as a type variable does (`read : Handle p ->
<FileRead p> String`), a literal of the label's domain (`Handle "config/*"`,
what `open "config/x"` renders as), or `*`, the domain's top (`Handle *`, what
`open dyn` renders as; a row spells the top by omitting the parameter, an index
argument cannot be omitted). Index slots are invariant (§6.4): `Handle
"config/app"` is not a `Handle "config/*"`. A name is an authority binder only
where something binds it — a named argument of type `String`, an
`Authority`-kinded index slot, a head's `Authority` parameter, a constructor's
existential binder; an atom or a qualifier naming a type variable is
`T-AUTHORITY-KIND`, and an authority binder in a type position, or a type in
an `Authority` slot, the same code.

An `extern data` head (`extern data Socket (h : Authority Net)`) has no
constructors: its only proof sources are the runtime catalog's signatures
that return it, trusted as any catalog row is, so its index is exactly the
authority the producing extern was granted (`netTcpConnect : (host : String) ->
Int -> <Net host> Result String (Socket host)`), and every extern that consumes
one is charged at its index (`netSend : Socket h -> … <Net h> …`). A field of
such a type carries its parameter, since no importer can build a value of it.
The handle is a token the runtime hands out once, so an extern given a closed
one answers `EBADF` (a second close is `Ok` and does nothing) and never acts on
the descriptor that took its number.
The number read from one (`socketFd`) is that token and grants nothing: no
extern that reaches an endpoint accepts a number. A program adds no proof
source: every extern it declares is a foreign one, whatever its name, and a
foreign extern's types must cross the C boundary, which an extern type does not.

A constructor may bind an existential authority by a kinded group leading its
fields, `data AnyHandle = AnyHandle (p : Authority FileRead) (Handle p)`.
Packing takes the argument's own index. A match arm or a function clause whose
pattern names such a constructor opens a fresh RIGID authority scoped to that
arm or clause: values may be related by it inside (`sameAs h s` with `h :
Handle κ` and `s : String @κ`), an unrelated literal does not lie within it,
and a declared bound does not admit it. The opened authority may not occur in
the scope's value type nor reach anything older than the scope
(`T-AUTHORITY-ESCAPE`), whatever makes the equation and however late: a goal posed
in the arm may be decided after the arm has ended (its instance chosen by a use further
down, or by a numeral's default), and it binds no older variable to a type that names the
opened authority then either
(`test/dict_fixtures/opened-goal-stored-rejected.mdk`,
`test/dict_fixtures/opened-goal-returned-rejected.mdk`). Such a goal is decided by the
binding the arm stands in. No scheme carries it: a caller could not name the authority to
find an instance at it, so a goal that would enter a scheme is refused where it is posed
(`test/dict_fixtures/opened-goal-scheme-rejected/main.mdk`). A row the scope performs at
the authority is checked against the enclosing declaration as any row is, so only the label bare admits it, and an
inferred row publishes it as the domain's top — the safe over-approximation of
§4. A `let` pattern cannot open an existential
(`T-AUTHORITY-EXISTENTIAL-SCOPE`): it has no end at which the escape could be
checked. The pattern of a `do` bind is the clause of a function whose body is the
rest of the block, and that body is its scope. Only `Authority` existentials exist; a type or row existential is a
parse error.

Each effect label has resolved declaration identity `(origin, name)`, independent
of its printed spelling. Imports and reexports preserve that identity and its
unique domain schema. Two modules' same-spelled declarations cannot be merged
by traversal order, even if their schemas happen to agree.

The directed value relation accepts `τ @qa` at `τ @qe` iff `qa ⊑ qe` and the
underlying types are compatible. An unqualified expected type forgets authority;
an unqualified actual value cannot gain a narrower qualifier without
expression-directed evidence. Arrow types compose this relation with variance.
A value qualifier reaches a type metavariable only through a directed flow: an
argument into a flexible slot (which receives an allowance above the value's
authority, so several values can converge), a declared parameter, a match
scrutinee, or an application's result; or through an equation with a type that
carries one. Undirected unification keeps a qualifier at the top of a type as it
does below it: a metavariable takes the qualified type whole, two qualifiers must
cover each other, and a qualified type equals an unqualified one only where the
qualifier admits the domain's top. It cannot tell which side is the value, so it
may not forget: the unqualified side would then be read at the qualified one.
Every judgment that knows its direction uses it. The type a caller supplies at a
clause's parameter flows into that parameter, so `go h = useAll [h]`, with
`useAll : List (String @"a.com/*") -> …`, takes a `String @"a.com/*"`; a field
read flows into the type its use gave it; the alternatives of a join, of an
or-pattern's binder and of an operator's operands flow into one slot. In
`p ++ "/x"` the result is a new value whose authority is `α`'s business. Ordinary polymorphic identity preserves
a qualifier through its argument and result flows. Forgetting a qualifier to an
ordinary value type safely loses precision; inventing one from an unqualified
value requires the expression-directed proof above. Branches join authorities.
Composition `g >> h` takes `g`'s own domain, qualifier included, and pipes
`x |> f` are the application `f x`. Mutable storage and authority indices are
invariant: every write must satisfy the stored qualifier.

Medaka remains rank-1 HM. A generalized alias can instantiate its scheme afresh;
a higher-order argument retains one instantiated monotype and its relationships,
not a new polymorphic scheme at each invocation. These terms do not select
dictionaries or change constructor layout. The enforcement projection in §8
does add hidden grant arguments; it does not make a higher-order argument
polymorphic.

## 5. Sub-effecting, escape, and the no-laundering law

Soundness is enforced at exactly two seams, both instances of the order `≤` (§2.4).

**The binding-boundary escape check.** When a binding `f` carries a declared row
bound `φ_decl` (from its signature) and inference gives its body `φ_inf`, the
obligation is

```
            φ_inf ≤ φ_decl                          -- inferred effects fit the declaration
```

else **`EffectEscape`**: `f` is declared with `φ_decl` but also performs the
atoms `φ_inf \ φ_decl` (where `\` is the per-label residual: a label absent from
`φ_decl`, *or* present with a param `p_inf ⋢ p_decl`). The diagnostic names the
offending atom — "performs `<Net "evil.com">` where only `<Net "a.com/*">` is
allowed."

**The laundering / covariant-position check.** Storing an effectful value where a
lower-effect type is expected must be rejected, *even point-free* — `launder =
emit` (binding an `<IO>` function to a pure-typed name) cannot erase the row.
This is a directed type/effect judgment, respecting arrow variance and invariant
indices. Equality and directed flow are distinct relations; neither may erase an
unproved row difference. Instantiation freshens quantified variables only: a
closed row cannot become a fresh allowance merely because its function is aliased,
passed as an argument, or composed with another function.
An unshaped receiving type variable is different: it has no existing arrow row
to preserve. Giving that slot a value shape may introduce positive inference
allowances, constrained by every supplied value's unchanged row. Those allowances
take their least solution before publication; they cannot manufacture an
unconstrained result effect. Domains and invariant arguments still use equality.

**No-laundering law.** *Every elimination of an effectful value flows its row into
the ambient effect; no construct discards or downgrades a row except by `sub` to a
larger one.* This includes forcing bindings, applying aliases/partial applications,
recovering fields, and invoking stored callbacks. A consequence: the effect of a whole program is `≥` the join of every
primitive it can reach — there is no syntactic hiding place.

**Decidability.** The two checks reduce to deciding `≤`, which reduces to deciding
each `⊑_{𝔻_L}`. The spec's domains keep `⊑` decidable: `Unit` trivial; `Prefix`
trailing-`*`/delimiter-terminated (no general globs); `Set` finite `⊆`; `Product`
pointwise. Banning general globs/regex is a *decidability* requirement, not a taste.

---

### 5.1 Universal declarations and publication

A declared signature is checked under an implication scope: its universally
quantified type, row and authority variables are caller-chosen constants; its
declared constraints are assumptions. Inference may solve local metavariables,
but may not choose a declared variable's value, identify distinct universals, or
let a local universal escape. The implementation's type and effects must satisfy
the declared type by the directed judgment under those assumptions.

Thus `quiet : Unit -> <e> Unit; quiet _ = ()` is valid because `<> ≤ <e>`.
`bad : Unit -> <e> Unit; bad _ = putStr "x"` is invalid because
`<Stdout> ≰ <e>` for arbitrary `e`. A wrapper applying an argument of type
`Unit -> <e> Unit` may perform `e`, but not `Stdout ⊔ e` without declaring it.
Inferred variables in unsigned bindings remain flexible.

On success publish the declared scheme, fresh-instantiable at each use. An
outermost effect annotation, such as `value : <Audit> Unit`, bounds the binding's
forcing computation; an effect on an arrow instead bounds application. For an
ordinary binding with no written forcing annotation, infer its forcing row
independently of the annotated value type. An explicit `<>` promises pure forcing.
A clause body runs when its last parameter is supplied, so its row is held to the
row on that arrow alone: with `f : A -> <p> B -> <q> C`, the body of `f a b = …`
performs within `q`, and `f a`, which runs no body, is charged `p` all the same.
An annotation on an expression or a local value bounds no forcing: the expression is
evaluated where it stands, as part of the body around it. A row its type leads with,
written or through an alias, is refused (`T-EFFECT-KIND-MISMATCH`). A row variable
in its type or its context is chosen where the expression is used, as a signed binding's is at each
use: a pure lambda annotated `Unit →^q String` runs under a closed row, and one that
performs `Stdout` or a caller's `e` adds it to the row it runs under. The body of a `test`
or a `prop` is judged as a binding's body with no written row.
An interface method without a forcing annotation also promises pure forcing:
generic clients must not depend on inspecting the selected implementation. Method
occurrences use the interface's declared forcing contract, shared with its value
type under one instantiation. Both supplied bodies and defaults must satisfy it.

Do not silently specialize the signature to whichever row or type the body
happened to choose. For recursive
groups, provisional recursive instances and rigid body-checking instances are
distinct; group publication waits for all required checks and scope escapes.

The same judgment checks ordinary functions, supplied methods, default bodies,
returned closures, stored callbacks and indexed constructors. A spelling-based
exception or a post-hoc scan of only the outer arrows cannot substitute for it.

## 6. Polymorphism: effect variables, generalization, and effect-poly data

**Effect-variable generalization (the HM rule for effects).**
`gen(Γ, τ, φ)` quantifies the type *and* effect variables free in `(τ, φ)` but not
free in `Γ`:

```
gen(Γ, τ, φ_force) = ∀ᾱμ̄κ̄. C ⇒ (τ ! φ_force)
  -- quantify eligible type, row and authority variables of (τ, φ_force, C)
  -- that are not free in Γ; preserve C with the same binders
```

so a higher-order function gets an **effect-polymorphic** scheme. The canonical
example:

```
map : (a →^e b) → List a →^e List b              -- one effect var e on the callback AND the result
```

The callback's latent row `e` is *the same variable* as `map`'s own latent row:
applying `map` to a pure function instantiates `e := ⟨ ⟩` (the whole call is pure);
applying it to an `<IO>` function instantiates `e := <IO>` (the call performs
`<IO>`). This is effect parametricity — the engine of `do`-notation, `fold`,
`andThen`, and every stdlib combinator threading caller effects through.

**The value restriction.** Naïvely generalizing an effect variable that escapes
into a mutable/aliased position is unsound (the classic ML let-generalization
hazard, transposed to effects). The spec requires generalizing effect variables
only at **syntactic values** so a generalized `μ` cannot be captured at two incompatible
instantiations. The set is `DICT-SEMANTICS.md` §4.1 G2's, its condition on references
that take evidence included: `cell : Ref (Unit -> <e> Unit); cell = fresh` does not
quantify `e` where the instance's `fresh` allocates. This is the effect analogue of the type-system value restriction
and is what keeps `gen` + open-row unification sound together. Variance-sensitive
subsumption is not equivalent to the value restriction and does not replace it.
Binding generalization includes the free variables of its forcing row and value
type together; restricted variables in either are lowered to the enclosing level.

A row variable a module-level binding keeps this way, as `r = Ref None` keeps the
row of the callback it will hold, belongs to no binding group: no caller chooses
it, and no one use fixes it. It takes the least solution over every use in the
module, instance, default, property and test bodies included, and each use is then
judged against that one row. So a store of a `<Stdout>` callback is accepted, and a
function declared pure that runs what `r` holds is refused, whichever is written
first (`test/effect_builtin_param_fixtures/module_ref_callback_reject.mdk`).

That is said of a row variable, so it holds once the binding's type has the arrow the
row is on. In `kept = Ref None` the element is a type variable, and the first use
checked fixes its shape, as for any type (HM). A use at a written arrow fixes it with
that arrow's row, which is no variable: after a function that passes `kept.value` where
an `Option (Unit -> <Stdout> Int)` is declared, the cell is at `<Stdout>`, and a later
store of a pure function is accepted at it. Where the store comes first, the element is
an arrow with a row variable, the uses give that variable its least solution, and the
cell is at the pure row. So the published type of an unannotated cell can depend on the
order of its uses; a signature on the cell fixes it.

An exported row variable that a module's uses constrain is solved there, and an importer is
judged against the solution. One that no use constrains is closed at the module's end too, or
the first importer checked would solve it for the others. Where it stands only at covariant
positions of the exported types it takes its least solution, the pure row, and the published
scheme quantifies it: a value at the pure row is one at every row, so `get () = kept.value` is
`Unit -> Option (Unit -> <e> Int)` at an `e` of each use. Elsewhere, as in `r : Ref (Option (Unit -> <_> Unit))`, no choice is least for every use,
and the export is refused with `T-EXPORT-OPEN-TYPE` until a signature names the row
(`HM-CORE-SEMANTICS.md` §1, clause 6; `test/effect_param_fixtures/module_ref_modules/`,
`test/effect_param_fixtures/module_ref_open/`). The file bounds
of §2.3 that name such a row are read after it is solved.

**Interface methods use the same universal-declaration rule (§5.1).** Substitute
the instance head first, then check the supplied or default body with every
remaining quantified type, row and authority variable rigid. Instance-head
parameters are not interchangeable with independent method variables. Checking
must respect every type position, including callbacks in tuples, fields and
indices, rather than inspecting only a method's outer arrow spine.

Return-only row variables are not wildcards. A method `quiet : a →^e Unit`
can be implemented purely for every `e`; it cannot choose `e := Stdout`.
Likewise a method may accept and ignore an effectful callback while remaining
pure. If it actually calls the callback, its immediate row must cover that
callback's row. Signature shape alone neither proves nor disproves that body
judgment. Dictionary selection never chooses or refines the caller's effect.

Earlier revisions imposed return-variable argument occurrence, argument-row
coverage, per-arrow intrinsic-atom checks, and post-unification absorption checks
as separate semantic restrictions. Their counterexamples are important
regressions, but the target is the single scoped checking judgment, not that
collection of implementation guards. For example:

- `(Unit →^e Unit) → Unit` admits an implementation that ignores its argument,
  but rejects one that invokes it.
- `(Unit →^{Stdout ⊔ e} Unit) →^e Unit` cannot invoke its callback without
  also declaring `Stdout`; ignoring it is sound.
- `a → b` cannot be implemented by returning a concrete function, tuple,
  or integer for caller-chosen `b`.
- Returning a closure delays its effect onto that closure's arrow; it does not
  remove the obligation. Fewer clause patterns do not weaken the judgment.

This supersedes the shape-only restrictions as *target semantics*. Existing
guards must not be removed from the implementation until the shared checker
covers their complete input populations; passing a partial migration does not
establish conformance.

The deferred-container rule remains unchanged: an independent callback row cannot
be identified with an instance-head row. A graded signature must express their
join in its result index. Supporting `Async` through that general signature is
the remedy, not a privileged exemption for one datatype or method family.

**Effect-polymorphic data.** An effect row can occupy an explicitly
`Effect`-kinded type-constructor argument:

```
data Async (e : Effect) a = Done a | Suspend (Unit →^e Async e a)
liftIO   : (Unit →^e a) → Async e a
async.run : Async e a →^e a
```

Construction stores a computation; elimination runs it. These are different
effect events. The index describes the stored computation, not the effects
already performed while constructing its container.

### 6.1 Kinds

```
Kind    ::= Type | Effect | Authority Label | Authority Label* | Kind → Kind | (Kind)
TyParam ::= name | (name : Kind)
```

Kind arrows associate right. `Effect` classifies rows; `Authority Label`
classifies a parameter in that label's declared domain, not a row. The label
must declare a domain: an atomic label has no authorities, so `Authority` over
one is ill-formed, and so is `Authority IO`, since `IO` is no label (§7). Compatible domain aliases give compatible
authority kinds. `Authority Label*` classifies a parameter that ranges over
the domain's patterns only (§2.3, §4.1); the label's domain must have
patterns other than `⊤`. Two kinds agree only when both or neither carry the
`*`.

### 6.2 Declaration sites

Kind annotations bind parameters on `data`, `newtype`, type-alias and
`interface` heads. Impl heads and `requires` clauses apply constructors;
their kinds follow from those constructors and the interface declaration.
Signature variables likewise obtain kinds from their uses. All the uses of one
variable in one signature, annotation, method type or impl head give it one kind:
a name written both as a row, `<e>` or `<Stdout | e>`, and as a type, the parameter
in `(Unit -> <e> Int) -> e -> <e> e`, is refused with `T-EFFECT-KIND-MISMATCH`.
An interface's constructor parameter gives its arguments their kinds as a data
type's does: under `interface Op (f : Authority FileRead -> Type -> Type)` a method
may write `f p Int -> <FileRead p> String`, and `p` is a signature-bound authority.

### 6.3 Partial annotations

A declaration can annotate only the parameters that need it. Unannotated
parameters may infer `Type` and arrow structure containing only `Type`;
any occurrence of `Effect` or `Authority` in a declaration parameter's kind
must be explicit. Thus `data Wrap f a = W (f a)` can infer
`f : Type → Type`, but `data Later e a = Wait (Unit →^e a)` needs
`(e : Effect)`. Adding an unrelated method cannot change a declared kind.

### 6.4 Kind consistency and indices

Every use must agree with its resolved kind. A `Type` parameter cannot appear
as an effect tail; a row or authority cannot be substituted for an ordinary
value type. A declared but unused `Effect` parameter is legal: a phantom index
does not itself store or discharge a computation.

A type applied to fewer arguments than it takes, where a constructor is
expected, reads each argument it writes at its parameter's kind, as the
saturated application does: in `Wrap (Later <Stdout>) Int` the row is the index
of `Later`, held as it is in `Later <Stdout> Int`, and `impl I (Later <Stdout>)`
is the instance at that row alone. A variable of an effect-indexed kind applied
in part is read the same way, `Wrap (m e) a` under `(m : Effect -> Type -> Type)`.

Effect and authority index slots are invariant. `F φ₁ a` and `F φ₂ a`
require equal indices, not merely `φ₁ ≤ φ₂`; a flexible index variable
takes the other side as its solution outright, as a substitution. Two effect
index rows are equal when each covers the other (§2.2, §2.4). Two atoms of one
label at different authorities are two members of the row, not one authority to
equate: `<Net h | ρ₁>` and `<Net "a.com" | ρ₂>` are made equal by giving each
open tail the atom the other side has, and `<Net h | ρ₁>` equals `<Net | ρ>`,
since the bare label covers `Net h`. Only a row with no open tail to take an
atom must cover it itself. Where only one side's tail is open and the two share an
atom, the equation leaves that tail undecided: `<Store p | ρ>` equals `<Store p | e>`
for `ρ = e` and for `ρ = <Store p | e>`. The scope that owns `ρ` takes the least
row its other bounds allow (§6.8), so `ρ` holds `Store p` only where something else
puts it there. An open authority κ in `<Store κ | ρ>` is that shared atom once a value
bounds it below by `p`: the other side covers `Store κ` only for `κ ⊑ p`, which leaves
`κ = p`. The atoms are compared element by element (§2.2): where the other side's atom
is `Store ("a" | q)` and the bounds of `κ` cover only `q`, the two share `Store q`, and
`ρ` must hold `Store "a"`, not the whole atom. An impl head
abstracts over an authority index — `impl I (Handle p)` covers every index,
since an instance is chosen by the type's head and the index is erased — so a
written term in an `Authority` slot is refused anywhere in an impl head, under
another type as at its top (`impl I (List (Handle "cfg/*"))`). This remains true when ordinary
type parameters have inferred variance. For example, covariantly widening the
index of `Sink e = Sink ((Unit →^e Unit) → Int)` would manufacture a pure
consumer of an effectful callback.

A phantom authority index can be meaningful for an abstract handle, but its
introduction must satisfy §4.1. An unused parameter on a transparent alias
provides no authority evidence; alias expansion does not invent a qualifier.

### 6.5 Requires chains

An interface's actual constructor argument must have the kind required by each
superinterface. A constructor of kind `Effect → Type → Type` cannot satisfy a
parameter of kind `Type → Type`. Imports preserve declared kinds, including
when an abstract export hides constructors.

### 6.6 Immediate and deferred composition

The plain and `Deferred*` interface families are peers. Plain composition runs
callbacks now and charges their rows on its arrows. Deferred composition stores
callbacks and records their rows in the result index. Its general contracts are:

```
deferMap  : (a →^e₂ b) → f e a → f (e ⊔ e₂) b
deferPure : ∀e. a → f e a
deferAp   : f e (a → b) → f e₂ a → f (e ⊔ e₂) b
deferThen : f e a → (a →^e₂ f e₃ b) → f (e ⊔ e₂ ⊔ e₃) b
```

The `DeferredMappable`, `DeferredApplicative`, `DeferredThenable`
hierarchy mirrors the plain hierarchy, with distinct `defer*` method names.
A `defer` block uses that family; `do` uses the plain family. Neither changes
instance selection according to a grade. A single shared grade is a restricted
instance of these contracts, not a license to identify independent caller rows.

`deferPure` introduces a fresh computation at any caller-chosen upper bound;
it performs and stores no effects. Choosing the empty grade is its least instance.
This is not a coercion from an existing `f ⟨⟩ a` to `f e a`: abstract indices
remain invariant. It permits a helper such as `deferWhen` to select between an
existing `f e Unit` and a freshly constructed `deferPure ()` at that same grade.
The implementation must satisfy this contract for every `e`, including empty.

In a qualified signature, the resolved interface declaration determines the
kind of each constrained constructor parameter. For example,
`DeferredApplicative m => Bool → m e Unit → m e Unit` quantifies `e` as an
effect row, not an ordinary type. These kinds are local to that signature;
an unrelated variable also spelled `m` inherits nothing.

Even an eager constructor arm must suspend its callback to implement the pure
deferred contract: `deferMap g (Done a)` constructs a suspended application,
not `Done (g a)`. An explicitly effectful eager API would need a different
arrow contract.

### 6.7 Deferred elimination

Every elimination that runs a stored computation charges its row at the point
of execution. Returning a stored thunk or inspecting a constructor does not run
it; applying it does. A result-index occurrence is not a charge on an arrow.
Thus `async.run : Async e a →^e a` is honest, while an implementation that runs
the suspended arm under `Async e a → a` violates the universal body judgment.

The rule applies equally to ordinary functions, supplied methods and defaults.
It is a consequence of the shared checking judgment, not an interface-specific
shape exception.

### 6.8 Joins and recursive inference

A grade join is associative, commutative and idempotent, with empty-row identity.
Sequencing joins effects without equating its operands. Independent callback
variables remain independent. Checking a symbolic join must not choose an
arbitrary decomposition or identify universal members to make a constraint fit.

Produced alternatives also have a type join: this is distinct from joining the
effects incurred while producing them. With equal parameter types, alternatives
`a -> <p> b` and `a -> <q> c` produce
`a -> <p | q> join(b, c)`. Merely selecting either closure does not incur its
latent row. The same rule applies to `if`, match arms and multiple source clauses.
Declared covariant data parameters admit recursive value joins; contravariant,
invariant and unknown parameters require equality. Effect-kind indices remain
invariant. A checker that cannot establish a join must report a type error, not
erase an effect or assume unknown variance is covariant.

A slot has an unknown variance when nothing declares it: the argument of an
applied type variable (`f a`, for a rigid `f` or one inference has not solved),
and a parameter of an `extern data`, whose values are built and consumed by
externs and so has no constructor field to derive a variance from. A flexible
`f` that a use solves to a declared constructor takes that constructor's
variance from then on: `pick : f a -> f a -> f a` joins two lists of callbacks
in either argument order and refuses two `Ref` cells at different rows in
either order.

When no alternative has a shape yet (two parameters, `if c then f else g`),
the join is recorded and decided at the end of the binding scope that owns
it, not by equating the alternatives: a later use may shape one of them
(`runPure g`), and the others are then shaped afresh from it, each keeping its
own latent row, and joined. A use that shapes the join's result first (an
application, an argument slot, an annotation) decides the join there, by
equality of the rows, as before joins were delayed, and with each alternative's
qualifier within the result's (§4.1): a closed slot fixes a callback's row,
which a caller-supplied row could meet only by equality. A join nothing
shaped is decided by equality, as for values that never become functions or
covariant data. A binding that generalizes
decides the joins recorded in its scope first, so it never generalizes over
an undecided join; a join whose alternatives are all variables of the
enclosing scope is handed to it instead, its result kept at that scope's
level. A join with any local alternative is decided in its own scope even
when its result already flows outward: handed out, it would let the binding
generalize that alternative while the join still ties it to the others. A top-level group decides every join it recorded. The result does not
depend on which of two statements comes first. A join of two alternatives
reaching each other only through an already generalized function (`sel : a
-> a -> a`) is an ordinary application, which unifies its arguments.

List and array literals join their element values before construction. Cons
joins its head value with the existing list's element type. Joining already
constructed mutable containers is different: `Array` and `Ref` remain invariant,
so a pure callback container cannot be widened to an effectful callback container
through branch selection. Any unknown alternative inferred to be a callback keeps
its own latent variable; another branch's closed row is not evidence that the
unknown callback is pure. Ordinary infinite-type rejection still applies.

Equality of invariant slots can solve their still-flexible inference variables.
For example, separate `Ref` constructor instances in one binding group may infer
one common callback allowance. This is not covariance of `Ref`: once either
element row is fixed, equality must preserve it. A singleton constructor
application with a pure callback must publish a pure element row, not an extra
open tail. If an inference allowance belongs to an enclosing binding, its bounds
and ownership transfer together and it is solved at that enclosing boundary.
An authority such a bound names transfers with it, so the inner binding does not
generalize it: in `outer k = let g h = tight h k in …`, with `tight : H p ->
(Unit -> <FileRead p> Unit) -> …`, `g` holds one `p`, which bounds the row of `k`. A bound with a row variable of the
inner binding's own (`<FileRead p | e>`) admits the row through that variable, and
`p` stays general.
An authority a pattern opened inside the inner binding (§4.1) names nothing there,
so within that bound it admits nothing.

Captured effects and an inference allowance are distinct: capture records what
a body performs; a shared clause or recursive inference variable can accumulate
lower bounds until its group is solved. The first pure clause cannot close that
variable before later clauses contribute. In particular a recursive equation
`φ = Audit ⊔ φ` retains `Audit`; equality unification must not discard the
concrete prefix. Recursive forcing and invocation summaries take the least
solution of their body equations before publication, independent of traversal
order. Intermediate arrows introduced by currying are pure; the final arrow
carries the body's summary. Constructing a closure does not invoke its body.

Recursive use assumes an allowance; it is not a new producer of effects. The
inferred published value must fit that allowance. A returned recursive value
contributes its assumed row to the actual result equation, where least solving
resolves the cycle. A caller's input row remains symbolic during this process.
If an inferred input allowance has lower bound `Audit`, its principal solution
may still contain other effects (`Audit | e`); exact effect-index equality does
not introduce such residual freedom. Unproved constraints must fail even when
their variables also occur in a recursive result.

An inferred input allowance that a use bounds from above takes a solution within
that bound. In `f b k = if b then pureOnly k else k ()`, with
`pureOnly : (Unit -> Unit) -> Unit`, the row of `k` must lie within `<>`, so `f`
has type `Bool -> (Unit -> Unit) -> Unit`; the same holds in a recursive group
where a signed member bounds the callback of an unsigned one. The solution is the
greatest row within every bound, so the function admits each callback its bounds
admit, and a louder callback is refused where it is supplied. A declared row
variable is never solved this way, and an atom at an authority a pattern opened
inside the function (§4.1) is left out of the solution: published, it would be an
authority the caller chooses.

Composition follows the same rule as ordinary application. If `f : a -> <p> b`
and `g : b -> <q> c`, then `f >> g` (equivalently `g << f`) has type
`a -> <p | q> c`. Constructing that closure does not perform `p` or `q`; invoking
it performs both. Pipe application performs the selected function's row now.
These constructs cannot introduce an unrelated result effect variable.

An inference allowance is not an effect variable supplied by a caller. It cannot
be performed, generalized, or published as an extra open tail. Compatibility is
a directed relation between rows, not an extra effect added to either row.
Ordinary callback variables remain in the least solution when their callbacks
are invoked; callbacks merely stored or returned contribute no invocation effect.

An inferred row occurring in a returned value is not thereby a declaration
universal. For example, applying `store : (Unit -> <e> Unit) -> Box e` to an
`Audit` callback constrains the returned index to include `Audit`. All arguments
at that occurrence constrain the same fresh instance; two callbacks with
different effects contribute their join, independent of argument order. A pure
lower bound alone does not fix an otherwise unconstrained row. Actual declaration
universals remain rigid throughout these judgments.

A signed binding has separate inferred and declared roles: its body summary
must fit the declared contract, while recursive uses and exported uses see that
contract. A pure implementation of a declared `<Audit>` operation therefore
still exposes `<Audit>`. Nested binding groups may retain a monomorphic
dependency on an enclosing group's summary, but that summary cannot escape its
own inference scope unsolved.

### 6.9 Dictionary orthogonality

Type, row and authority variables share a scheme's instantiation but have
different solving rules. Dictionary selection depends on interface/type
evidence, not effect parameters. Neither a selected implementation nor the
runtime dispatch route may refine the caller's declared effect contract.

Effect-independent selection does not erase the typing obligations of the
selected instance. Repeated occurrences of a head variable must denote the
same full type, including effect rows, qualifiers and invariant indices.
Candidate-shape equality cannot establish that proof; unresolved obligations
remain pending and must be discharged before successful publication. Failure
of an effect obligation does not rank or select another instance.

An instance head is a declaration (§5.1): the type, row and authority variables
it writes are quantified, and its methods are checked with them rigid (§6). A
row the head writes out is part of the type the instance is declared at. So
`impl Runner (Unit -> Int)` is the instance selection finds for every
`Unit -> <r> Int`, and it holds only at `r = <>`; at any other row the use is
an error, reported at the use, whatever other instances are in scope. A head
row variable takes the goal's row, one row wherever the head repeats it, and
a `requires` clause that names it poses its goal at that row. The rule reads
the same in both directions: a method that returns a value of the head's type
returns it at the head's rows.

A context a scheme carries is part of the scheme, so a use instantiates it
with the type: the goal `h inc` poses from `h : Runner (a -> <b> c) => …` is
at this use's `a`, `b` and `c`, rows and authorities as well as types. The
obligation is judged where the instance is selected and the goal's rows are
settled. A binder that keeps a goal as written selects nothing, so nothing is
judged there, and each use is judged at its own row; a binder that selects an
instance for a goal over a row it would quantify is held to the head's row
where it stands.

A local binding leaves a goal to the enclosing one when the goal still has a variable, be it a
type, a row or an authority, names no type variable that every member of the local group
quantifies, and no evidence in scope answers it as it stands: the head of an instance that would
answer it writes another row
(`test/dict_fixtures/goal-joined-row.mdk`, `test/dict_fixtures/goal-joined-row-rejected.mdk`),
or its types select none yet. A top-level group leaves one to the module when it also reaches, through the goals
it shares variables with, a type variable that no binding owns. In
`outer x y = work (g ()) + (x - 1)` with `g () = Job (conv x y)`, the instance of `Conv` is known
only once `outer` gives `x` its type, and it then fixes the row of the `Job` as that of `y`. So
the rows and the authorities such a goal names are the enclosing binding's, less those a
signature of the group declares and what a relation holds above a declared one, as is every
authority of the local that a relation joins to one of them: no scheme of the local group
quantifies one, and the local has one row for all its uses, which the enclosing binding solves
as it does its own choices, and the module's root as the rows of a module-level value
(`test/dict_fixtures/goal-left-to-module.mdk`,
`test/dict_fixtures/goal-left-row-rejected.mdk`,
`test/dict_fixtures/goal-left-row-chained-rejected.mdk`). Were one quantified, each use
would take a copy that the instance never reaches. A goal that the scheme itself carries is not
left: each use poses it afresh, at rows and authorities of its own
(`test/dict_fixtures/goal-carried-row.mdk`, `test/dict_fixtures/goal-carried-row-rejected.mdk`).
So a row that such a goal names stays a variable of the scheme even where the type names it in
no argument or result, only in the row the binding runs. `g x w = work (conv x w)` has the type
`Conv a b (Job e) => a -> b -> <e> Int`; the least solution of `e` at the binding would be the
pure row, where the instance a use selects gives an effect
(`test/dict_fixtures/goal-context-row.mdk`, `test/dict_fixtures/goal-context-row-rejected.mdk`).
The scheme quantifies such a row or authority too where only its context has it, as the inner
`conv` of `outer x y = conv x (idH (conv x y))` does
(`test/dict_fixtures/goal-context-index-each-use.mdk`,
`test/dict_fixtures/goal-context-index-each-use-rejected.mdk`), and one is carried that reaches
the type only through a type variable of another goal of the context: the scheme quantifies that
variable with those of the type
(`test/dict_fixtures/goal-joined-through-context.mdk`,
`test/dict_fixtures/goal-joined-through-context-rejected.mdk`). What holds of a row holds of an
authority: `g x s = rd (conv x s)`, with `rd : (p : String) -> <Env p> String`, has a type at the
authority a use's instance gives
(`test/dict_fixtures/goal-context-authority.mdk`,
`test/dict_fixtures/goal-context-authority-rejected.mdk`).

What the body gives such a variable is a bound from below and not its solution. In
`g k = conv k (Job loud)` the row of `loud` is included in that of the goal's `Job`, which may
hold more, as it may at the direct call: the scheme's goal is `Conv k (Job <Stdout | e>) b`, with
`e` the use's to choose. An authority variable the body bounds so is quantified with its
bound, as a residual of the scheme (§4.1)
(`test/dict_fixtures/goal-context-row-included.mdk`,
`test/dict_fixtures/goal-context-row-included-rejected.mdk`).

The rows and authorities that a written context names are its declaration's own, declared as those
of its type are, though its type names none of them: rigid in the body, and quantified, so that
each use answers the context at its own
(`test/dict_fixtures/goal-stated-index-each-use.mdk`,
`test/dict_fixtures/goal-stated-index-each-use-rejected.mdk`), and a row of the type may name an
authority that the context alone binds, as in `g : Cv k a (H p) => k -> a -> <Env p> Int`
(`test/dict_fixtures/goal-context-binds-authority.mdk`,
`test/dict_fixtures/goal-context-binds-authority-rejected.mdk`). So the type that `check` prints for
a binding is accepted as its signature where its context names no type variable that its type lacks
(DICT-SEMANTICS §4.1 G5, [#4121](https://github.com/MedakaLang/medaka/issues/4121)). That is one rule for every
declaration that can write a context: the signature of a binding, the type of an interface's
method, for the body an instance supplies and for a default body alike
(`test/dict_fixtures/contract-method-row.mdk`,
`test/dict_fixtures/contract-method-row-rejected.mdk`,
`test/dict_fixtures/contract-default-row-rejected.mdk`), and the `requires` of an instance, for
each of its methods (`test/dict_fixtures/contract-requires-row.mdk`,
`test/dict_fixtures/contract-requires-row-rejected.mdk`). An expression annotation is no such
declaration: its type variables are its own to declare, and its rows and authorities are chosen
at the use (§5.1). While the annotated expression is checked they are the annotation's and no goal
in it chooses them; once it is, a goal of the annotation's context takes the rows and authorities of
the predicate of its types that the enclosing declaration states, like any other goal of that body
(`test/dict_fixtures/goal-annotated-under-signature.mdk`,
`test/dict_fixtures/goal-annotated-under-signature-rejected.mdk`).

**Goals that are one.** Two goals an unsigned binding carries are one goal, with one dictionary
and one instance of each index, when they are the same but for variables that are *the goal's
alone*, place for place. A type variable is the goal's alone when no member's type has it. A row
or an authority is when the members' types have it nowhere, or only among the effects the binding performs when
it is called; and when no relation holds it above anything, or both are held above the same
terms. Goals that share such a variable are compared together, as one set. So
`f1 k x = f0 k x + f0 k x`, where each call of `f0 k x = work (conv k x)` poses
`Conv k a (Job ?)`, has the one goal `Conv k a (Job e)` and the row `e`
(`test/dict_fixtures/goals-alike-are-one.mdk`).

Making two goals one equates their variables, and an equation admits no program that the two
goals apart would refuse: it is one of the choices a use could make of them. What it could do is refuse one, and
the conditions are what prevent that. An instance is selected by types, which the two goals have
in common, so one instance answers both at every use; it determines each variable from the same
terms, or leaves both open. In a performed row the two stand joined, `<e1 | e2>`, which is
`<e>` where they are equal. Two rows a type tells apart stay two: `h k x y = (conv k x, conv k y)`
has two, one for each half of the pair, and a caller that runs the pure half performs nothing.
So do two goals held above different terms, which an instance may answer differently:
`g k = two (conv k (Job quiet)) (conv k (Job loud))` makes the two results one type and so one row, but not the
arguments, and that row has what `loud` performs
(`test/dict_fixtures/goals-alike-apart-rejected.mdk`). Without the rule a context has a goal for
each call of a function that has one, and doubles where each function calls the one before it
twice.

A row or an authority that a signature declares does not leave with a goal that names it: each
caller of the signature chooses one, and no enclosing binding has it to solve
(`test/dict_fixtures/goal-names-declared-row.mdk`). Its scope ends when the body is checked, so
where the goal is decided after that and its instance would make the variable another declared
one, a written term, or part of the type of anything older, the equation is the error
(HM-CORE-SEMANTICS §4; `test/dict_fixtures/goal-names-declared-row-rejected.mdk`,
`test/dict_fixtures/goal-names-declared-authority-rejected.mdk`).

A binding settles its goals before it solves its rows and authorities: improvement,
determination and numeric defaulting come first (DICT-SEMANTICS §3, §6), then the index equations below, and
only then the least solutions of §4. The order is one for a local group, a top-level
group, a method or default body, and a `test` or `prop` body, and the module settles what
was left to it before its root solves (`test/dict_fixtures/goal-row-passed-on.mdk`,
`test/dict_fixtures/goal-row-in-method.mdk`,
`test/dict_fixtures/goal-row-left-by-signed.mdk`). A row solved first would be the pure one
where a goal still to be decided gives it an effect.

**Index equations of a goal.** Selection, improvement and determination compare types and
neither rows nor authorities, so a goal whose types are known can still have open indices.
When one instance answers the goal whatever its open variables become, and no evidence in
scope answers it or could once a signature's types are met, the instance is taken at the
goal: where its head writes one variable twice, the goal's two types there are one type, rows
and authorities included, and the same holds through its `requires` and its supers'. Each equation is solved by a variable of the goal that
inference may still solve (`test/dict_fixtures/goal-repeated-head-authority.mdk`,
`test/dict_fixtures/goal-two-locals.mdk`), and a value's own authority is part of its type here
(`test/dict_fixtures/goal-value-authority.mdk`). A variable equal to a join that holds it, `v = (e | v)`, covers
`e` and may cover more: it becomes `(e | w)`, `w` new
(`test/dict_fixtures/goal-joined-authority.mdk`). A row or an authority the head writes out is
the goal's where the goal's is still a variable (`test/dict_fixtures/goal-head-row.mdk`), and
the goal is held to it where the instance is judged, as above. A row or authority variable
the head writes alone at some place is the goal's term there, and so it is wherever else the
head writes it (`test/dict_fixtures/goal-head-row-twice.mdk`); one it writes only beside
something else, as in `<Stdout | e>`, gives no equation. A goal whose types are closed
is settled so too while a row or an authority of it is open, in a local's scope as in a
top-level group's (`test/dict_fixtures/goal-row-in-local.mdk`), and what an instance answers
so is no predicate of a recursive group
(`test/dict_fixtures/goal-answered-in-group.mdk`). Because types alone are compared, a goal
beside one being determined does not refute an instance over an index that is still open
(`test/dict_fixtures/goal-key-by-goal.mdk`), unless the head has one type where the goal has two
whose rows nothing makes one, as `<Stdout | e>` and `<>`
(`test/effect_param_fixtures/group_sibling_goal_reject.mdk`), and a prerequisite is determined by its types
(DICT-SEMANTICS §3, "Through a prerequisite").

A goal need not be ground for an instance to be selected for it. `rank xs`
at `Rank a (Unit -> <> Int)`, `a` the binder's own variable, is answered by
`impl Rank a (Unit -> <Stdout> Int)` whatever `a` becomes, so the selection
is made where the binder stands and no use of the binder poses the goal
again. Such a goal is held as a ground one is: to the head's rows, to the
head's absence of authority, and through the instance's `requires` and its
supers'. The instance held is the one dispatch selects, the most specific
that matches with the binder's variables rigid, and not the first declared. A
goal a given of its own scope answers selects nothing and is not held: a
context on the binder, an instance's `requires`, a context an annotation
inside the body writes, the goal a local definition keeps for its uses. A
goal over bare variables a binder quantified is the binder's to carry. A goal
with a variable no binder has quantified (`via []` for `via : Rank a b =>
List a -> b`) selects nothing, yet a route is made for it when one instance
alone unifies with it or those that do have a least one. Unification compares
neither rows nor authority, so that instance is held as a selected one is, at
the types the unification gave the goal's variables: its head's rows and
authority, its `requires`, its supers'. A head that writes one variable twice
(`impl Conv k a a`) holds only where the goal's two types are one type, rows
and authority included; an instance converts neither. This holds for a
signed function, an unsigned one, a method body of an instance whatever makes
the instance parametric (a type, a row or an authority variable), and a goal
reached through another function's context. It holds also where no call
poses the goal: a member of an unsigned recursive group that calls its
partner owes the partner's goals, and one on a variable its own type does not
mention (`od n = ev n []`, where `ev`'s goal is on the element type of its
list) is the member's to answer from the instance that reaches it: the one the
verdict on the goal counts, the group's other goals having ruled out the rest
(`test/effect_param_fixtures/group_sibling_goal_reject.mdk`). A use of
that member from outside the group owes the same goal, and is held in the same
way (`test/effect_param_fixtures/group_partner_goal_reject.mdk`).

An instance head states no authority. A type it writes is unqualified, which is
the type at its domain's top (§4.1: an unqualified type forgets authority), and
a qualifier or an authority literal in a head is refused at the declaration; a
variable it writes takes the goal's type whole, qualifier included. So
`impl Mk (List String)` is the instance selection finds for every
`List (String @q)`. Whether it holds at a `q` below `⊤` is a question of what
the interface does with its parameter.

An interface is the record of its methods and of its superinterfaces' records,
and an instance's dictionary is that record at the instance's head. A
dictionary built at one type serves a goal at another where the record at the
first is usable as the record at the second, by the order on types (§5). So an
interface's parameter has a variance, inferred as a data type's is (§6.4) from
its occurrences in the methods' types: an argument position takes the parameter
in, a result position gives it out, and a position under a type constructor
takes that slot's variance. A superinterface's parameter counts at the
superinterface's variance. A method's own context is an argument, a dictionary
the caller gives, so it counts at the other sign. A default body adds nothing,
since it is held to its method's type. The judgment is of the interface and not
of an instance, and each parameter of an interface is judged by itself.

The head's type is the wider of the two, so the instance holds at every `q`
where the sign of the position in the head, composed with the parameter's
variance, is that of an argument:

- `sz : f -> Int` takes its parameter in, so `impl Sz (List String)` serves
  `Sz (List (String @q))` at every `q`, and the goal keeps its qualifier
  (`test/dict_fixtures/goal-consumed-authority.mdk`). `Display`, `Debug`, `Eq`
  and `Hashable` are such interfaces.
- `mk : Unit -> f` gives its parameter out, so `impl Mk (List String)` produces a
  `List String` and never a `List (String @"a.com/*")`. At a head that takes a
  text in, `impl Mk (String -> Unit)`, it serves `Mk (String @q -> Unit)`.
- `idf : f -> f` does both, as `Semigroup`, `Ord` and `Num` do, and
  `impl Id String` returns an unqualified `String` whatever it was given. At
  `impl Id (List a)` the elements keep their qualifier, because the head's
  variable carries it.
- A parameter no method names, or names only under a slot that holds nothing of
  it, serves every goal: `impl Mark String` of an interface with no methods, and
  `nm : Proxy a -> String` where `data Proxy a = Proxy`, in whichever module
  `Proxy` is declared
  (`test/effect_param_fixtures/interface_variance_modules/phantom_accept.mdk`).
- A parameter that stands for a type constructor (`f` in `f a -> Int`) is held at
  the head's own type: nothing says how the constructor uses its argument
  (§6.8).

Elsewhere the instance holds only at `q = ⊤`
(`test/dict_fixtures/goal-consumed-authority-rejected.mdk`). Where `q` is an
allowance the use chose, a value passed to a method of the instance, the
allowance rises to the top: the argument is used at `List String`, its
qualifier forgotten, as it would be by a function over `List String`. Where `q`
is written, or is a binder's authority, the use is an error: the instance was
checked at `List String`, and a string it gives back is bounded by nothing. An
instance reached through another's `requires`, or through a constrained
function's dictionary, is held the same way: the dictionary is built at the
instance's head and passed anywhere, so a use of it is at that type or at one
the dictionary serves. Which instance is selected, and the dictionary that is
built, are the same whether the goal is qualified or not.

The allowance can reach the goal after the group that posed it has closed: a
helper over a module-level cell that no use has typed yet leaves its goal to the
module, and a later group stores a bounded string. So the module settles every
goal again before its root solves, and the order of the groups and of their
statements does not count
(`test/effect_param_fixtures/module_cell_late_bound_accept.mdk`,
`test/effect_param_fixtures/module_cell_late_bound_reject.mdk`).

Where the instance serves the goal, nothing raises the allowance, and it settles at
the least solution (§4.1), as at a call of a function that takes the value in. So a
function with no signature that hashes, compares or shows what it stores gives its
result the bound of what it stored, and a caller that needs a wider one writes the
signature (`test/effect_param_fixtures/unsigned_helper_keeps_bound_reject.mdk`).

The rule is proved of the record of methods in `formal/effect-core`
(`EffectCore/Variance.lean`), and the compiler is measured against it on every
small method type (`test/formal_agreement.sh`).

An operator's operands are arguments of its method. `p == q` and `xs < ys`
pose their goal at the slot the operands flow into, not at an operand's
written qualifier, so comparing qualified values needs nothing of them, and
two operands need not share a qualifier. `xs ++ ys` over a
`List (String @a)` and a `List (String @b)` is a list qualified by the join
`a ⊔ b`, and unqualified when either operand is; at the top of a type the
result of `++` remains `α`'s business (§4).

Precision, not soundness, is what the rule costs: `sort [a, b]` at
`Ord String` returns unqualified strings, since nothing in `Ord`'s type says
its methods return only what they were given.

A given is evidence built at one type. It answers a goal only when the goal is
that type, rows, qualifiers and authorities included: `Runner (Unit -> Unit) =>` does not
answer `Runner (Unit -> <Stdout> Unit)`, and under `Id (List String) =>` a use
at `List (String @q)` is the use at `List String` an instance at that head
gives. Two authorities are compared as two rows are: under `g : Sz (H p) => H p -> Int` the goal
`Sz (H q)` of an unsigned local at an authority `q` of its own is another goal than the given's, which
the local's scheme carries or an instance answers
(`test/dict_fixtures/goal-local-authority.mdk`,
`test/dict_fixtures/goal-local-authority-rejected.mdk`). A row or an authority of the goal that is still a variable inference may solve is no type
of its own yet. Where the goal and one predicate in scope agree in their types, no other
predicate in scope and no instance does, the predicate is the evidence and the goal is at its
rows and authorities: `g : Conv a b (Job e) => a -> b -> <e> Int` with
`g x w = work (conv x w)` runs `e` (`test/dict_fixtures/goal-answered-by-given.mdk`,
`test/dict_fixtures/goal-answered-by-given-rejected.mdk`,
`test/dict_fixtures/goal-two-givens-rejected.mdk`,
`test/dict_fixtures/goal-local-authority-no-instance-rejected.mdk`). The type variables that a
signature or an annotation declares are rigid in that comparison: under
`(Mk a (Job e), Mk b (Job f)) =>` the goal `Mk a (Job ?r)` has the one predicate `Mk a (Job e)`, since
`b` is never `a` (`test/dict_fixtures/goal-declared-variables-rigid.mdk`,
`test/dict_fixtures/goal-declared-variables-rigid-rejected.mdk`). Where two predicates have the
goal's types and nothing fixes its index, the error names them both. Where an instance has the
goal's types and the predicate of those types does not hold as the goal stands, the goal is
the instance's. An annotation's context states every goal over the
type variables the annotation declares that no instance answers as it stands, and is no evidence for
one: a goal that neither covers is refused (DICT-SEMANTICS §4.1), and one whose types a single
predicate has takes that predicate's rows and authorities. The enclosing binder discharges it where
the expression is used. A goal of an unsigned local inside the annotated expression is held to the
same context (`test/dict_fixtures/goal-annotated-nested-let.mdk`,
`test/dict_fixtures/goal-annotated-nested-let-rejected.mdk`,
`test/dict_fixtures/goal-annotated-local.mdk`,
`test/dict_fixtures/goal-annotated-local-rejected.mdk`). A goal a given answers is not also reduced through an instance. The rule
is the same for a given written in a signature, one an impl `requires`, one
reached through a superinterface, and for a goal whose other arguments are still
variables: `Conv a String =>` does not answer `Conv a (String @"a.com/*")`.

Two predicates that differ only in a row, a qualifier or an authority index are
two predicates. An inferred context keeps both, each judged where it is used, unless
they differ only in variables that are the goal's alone ("Goals that are one"
above), and a written context may hold both, each goal answered by the given at its own type.
A type in a `requires` clause is read as it is written, so
`requires C a (String @"a.com/*")` is a goal at that type.

Historical design alternatives and dated implementation observations are in
[the design history](archive/EFFECTS-DESIGN-HISTORY.md); they are not additional
semantic restrictions.

## 7. The capability semantics: effects as a verified manifest

This is the operational *point* of the discipline. Effects produce a
**capability manifest**; the host gives the labels their resource meaning.
Rows and qualifiers erase as types, while file confinement retains authority
grants for runtime checks (§8). There is no in-language effect handler.

**Every label is a host capability.** There is no internal/purity-tracking label
class — a label is a host-granted authority; the platform supplies the primitive
that performs it; **parameterizable** (carries a domain); **emitted to the
manifest**. Examples: `Net, FileRead, FileWrite, Env, Exec, Stdout, Stderr,
Stdin, Clock, Rand, Signal`, and every user `effect Foo`. (An earlier design carved out
an "internal" class — `Mut` for mutable state, `Panic` for divergence — with no
host meaning and no manifest entry. That class was removed 2026-07-14: mutation
is now untracked and `panic` is an ordinary control-flow primitive, not an
effect label. See [`MUT-SCOPING-DESIGN.md`](../design/MUT-SCOPING-DESIGN.md) for
the history.)

**`IO` is shorthand.** `IO` is not a label. Written in a row, it stands for the
**host labels the program's target grants**, each over its whole domain, and the row is
read with those labels in its place: no row the checker holds, no manifest and no policy
has an entry named `IO`. With no target selected, on `llvm/native-posix`, and under
`medaka run` without a target, that is all twelve host labels (`<IO>` is `<Clock, Env,
Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout>`); under a
narrower profile it is that profile's grants (on `wasmgc/node`, the nine labels it grants,
without `Exec`, `Net` or `Signal`), and on `wasmgc/wasi-p2`, which grants no host label,
`<IO>` is the empty row. One reading holds for every module of the program, the shipped
stdlib included. So `<IO>` and the labels it stands for are one row in two spellings, a
narrow row fits under an `<IO>` annotation as it fits under those labels, and an `<IO>`
definition that performs a label the target does not grant is a type error at the site
that performs it. A message prints a row that holds all twelve host labels whole as `IO`,
and any smaller row label by label. Three places do not take the shorthand, since each
states one fixed set of labels: an `extern`'s type (`T-FFI-IO-ROW`: the row says what the
host function performs, on every target), a policy file, and `--allow`.
`FFI` ([#2071](https://github.com/MedakaLang/medaka/issues/2071))
is not among them, by design — `<IO>` does not cover `<FFI "c*">` — because FFI
crosses a trust boundary the shorthand is not meant to paper over; see [`CAPABILITY-PLATFORM.md`](../design/CAPABILITY-PLATFORM.md) §8
and [`KNOWN-GAPS.md`](../KNOWN-GAPS.md) for why that boundary matters.

**Manifest extraction.** The capability manifest of a module is

```
M(module) = verified-row of the module's entry point(s)
```

— the verified forcing row of the entry binding, joined with the effects incurred
by the host's declared invocation protocol (calling a function or running an
effect-indexed entry computation), unfiltered,
with each label's verified parameter rendered (`drender`). For
`Net "idp.example.com/*"` the manifest records `idp.example.com/*` as the sole
permitted outbound authority. A label that holds a set (§2.2) records an
array of its elements: `Net = ["a.com/*", "b.com/*"]`, or an array of inline
tables for a Product. A policy may give a label several entries, which admit
together what any one admits. A `Net` authority names an endpoint the program
may dial or bind; a socket accepted through a bound endpoint is exercised at
that endpoint's authority, and waiting for a descriptor to become ready is a
timed wait (`Clock`), not an operation on an endpoint. Observing a process
signal reaches no endpoint either: the runtime's signal externs
(`signalWatchRaw`, `signalPendingRaw` and `signalUnwatchRaw`, which the `signal`
module wraps) perform `Signal`, an atomic label that `IO` includes and `Net`
does not. It covers observing the signals sent to the process and delaying
their effect, never sending one. The
process's own id, the machine's name and the number of processors
(`processIdRaw`, `hostNameRaw`, `cpuCountRaw`) are `Env`, as the working
directory is. Reading the command line (`args`), the build stamps
(`buildCommit`, `buildDate`, `buildFingerprint`) and the platform (`buildTarget`)
performs no label: the command line is fixed when the process starts and the
others are constants in the binary, so there is nothing for a host to grant or
refuse. Asking whether a descriptor is a terminal, and of what size
(`isTerminalFd`, `terminalWidthFd`, `terminalHeightFd`), has no label of its own
either; only the standard library can name those externs, and `term` charges the
label of the stream it asks about.

**Linked libraries.** A native program is linked with the C libraries its
packages declare ([`MANIFEST.md`](MANIFEST.md), `[foreign-libraries]`), those of
a dependency included, whether or not a module of that package is imported. A
linked library is foreign code inside the program, and it can run when the
program is loaded, before `main`. So the manifest `medaka manifest` prints and
`check-policy` judges holds `FFI "c/<name>"` for each library of that link,
joined with what the row performs: a program whose row is `<Stdout>` and whose
dependency declares `z` has the manifest `FFI = "c/z"`, `Stdout = true`, and a
policy admits it only with an `FFI` grant that holds `"c/z"`. Both verbs name
the manifest line that asked for the library, and a policy's refusal names the
libraries whose own element it does not admit. The element names the library
and not where the linker finds it: a search directory of the root manifest is
the project's own choice. Both verbs judge one profile, the project's or the
one `--target` names, and a `main` that profile refuses (a label it does not
grant, a reached extern it has no binding for) has no row to print or to
grant: each gives `check`'s refusal. A function that is not the entry is no
program the profile judges, so `--fn` of another name prints and judges its
row as before. Under a profile of another backend the program is linked
with none, and a note names what a native build of the same file would link,
which the verdict does not cover. `medaka run` links nothing, so `run --policy` judges the row
alone. The profile a built binary carries is made from the row alone, and the
kernel takes it after the program is loaded: code a linked library runs at
load is held by nothing.

**The invocation summary.** The host forces the entry, calls it, and may invoke
any function value the entry hands back; a function value the host supplies is
the host's own. So the effects charged are the forcing row joined with every
row that sits in a position the entry controls, read off the entry's type by
declared variance (§6.4). Starting positive at the entry's type:

- an arrow in a positive position charges its row; its result keeps the
  position and its domain flips it. An arrow in a negative position is the
  host's, so its row is not charged.
- an argument of a type constructor takes the constructor's variance for that
  slot composed with the position. An invariant slot is both positive and
  negative, so it is charged. A slot whose variance the checker cannot see is
  read as invariant.
- an effect index (`Async <Net> a`) in a positive position is charged.
- a tuple's elements keep the position.
- a data type whose constructors the entry's module can name is also
  opened: each constructor field is read at the type's own position, so a
  row written inside a monomorphic field is charged. Only the type's
  authority arguments are substituted into its fields, once per distinct
  authority arguments. A type or row argument is charged where it lands, by
  the slot's variance, so the opening need not see it; that requires the
  variance of every slot to be the least fixpoint of the declaration's
  occurrences (§6.4), never a more covariant approximation. A builtin
  type, and a type whose constructors another module
  keeps (an abstract or private type, or any newtype declared elsewhere), is
  read through its variance only: the host holds such a value but cannot
  apply anything inside it. The declaring module's own functions can, but
  running a value through one is a call of that function, charged when the
  host makes it, not an effect of invoking the entry, so the protocol does
  not open such a type.
- a slot whose parameter is an effect row or an authority is an index, and
  an index is invariant (§6.4), so an effect index is charged in either
  position. That over-charges an index a type only ever uses covariantly
  where the type sits in a negative position, which is safe.
- a variable, of a type, a row or an authority, in a charged position is the
  host's to choose, and charges nothing, unless a goal of the entry's context
  names it. The instance that answers the goal determines that one (§6.9),
  and a host chooses no instance. So where a goal names a variable in a charged
  position, everything it could become is charged: each type of the goal, and of
  the head and the `requires` of an instance whose types admit the goal, is read as
  an invariant argument is, and so is each goal that shares a variable with it. An
  authority so determined is not known, so its label is charged whole.
  `plugin k = work (conv k (Job loud))` has the manifest `Stdout`, by its
  goal, though its own row is a variable. Every goal of the entry's scheme is read so,
  one whose arguments are all variables included, and a method's scheme has the predicate of its
  interface beside the context its signature writes: the entry `mk` of
  `interface Mk k r where mk : k -> r` is charged with what the instances of `Mk` give.
- a goal that names a variable in a charged position, and that no instance in the
  program answers, is unanswered: a module that imports these can declare its
  instance, and that instance can perform any effect. No list of labels covers it, so
  `manifest` prints it as `# unresolved` under the labels, and every policy refuses the
  entry. An instance whose head admits the goal answers it when each goal of its `requires` is
  answered, and what answers is the least such set: under
  `impl Mk (Box a) (Box b) requires Mk a b` alone nothing answers `Mk k r`, since each answer would
  need another, and with `impl Mk Bool (Job <Stderr>)` beside it something does.
- **the verdict speaks for the modules given.** A goal that names a variable in a charged
  position and that the program does answer is open still: a host can declare an instance for a
  type of its own and call the entry at that type. That instance is the host's own code, as a
  function value the host supplies is, so what it performs is not charged and the verdict stands.
  Both verbs say so in one line for each such goal: `manifest` as `# open`, and `check-policy`
  under its verdict. A goal that is one type variable, `Num a`, has no line: its instance chooses
  no type, since the host names `a` where it calls the entry.

`manifest` and `check-policy` share this summary
(`compiler/types/effect_invocation.mdk`).

**An executed `main`.** `run` and a built binary execute a program's `main`
themselves. A `main` whose value is not `Unit` is printed with `println`, and an
`Async` main is driven by `async.runMain`. The manifest of `main` is therefore
its invocation summary joined with the summary of that wrapper applied to it:
`main = 6 * 7` has the manifest `Stdout`. `manifest`, `check-policy --fn main`,
`run --policy` and a target profile's check all read this one manifest, so what
a host is told about a program is what running it performs.

**A run held to a policy.** The comparison of a manifest with a policy is one of
text: the row `<FileRead "cfg/link/*">` lies within the grant `"cfg/*"` whatever
`cfg/link` is on disk. A bound is a set of real paths (§2.3), and a link the
host made at `cfg/link` gives the row's bound real paths outside `cfg/`. So
`run --policy` also places the policy's elements around the run as bounds, at
each label the runtime holds calls to (`FileRead`, `FileWrite`, `Exec`, `Net`),
outside every bound the program declares: each file the run reaches, and each
program it starts, lies within the real paths the policy's elements name. A label
the policy grants whole has no such bound. `check-policy` has no run to bound,
and a binary built after it is held by its own rows alone.

On Linux `run --policy` also gives the policy to the kernel before the
program's first step, as a profile that holds the process and every process it
starts (`medakaConfineRun`, `runtime/medaka_rt.c`). The profile is made of
files and whole directories, so it admits at least what the bounds admit, with
three exceptions: an exact `FileRead` or `Exec` element is the file present
when the run starts (or the directory that holds it, when a `FileWrite`
element admits the same file), no `FileWrite` grant reaches `/proc` or `/sys`, and an
exact `FileWrite` element that names a directory already there gives no rule.
A write rule also lets its directories be listed, which `fsync` of a directory
needs.
The profile also admits a temporary directory made new for the run, which
`TMPDIR` names from the program's first step and which is removed after the
run ends; the run's own calls are still judged against the policy's bounds.
`--no-confine` leaves the kernel out, and a kernel without Landlock or
seccomp filters, or with Landlock older than Linux 6.2, refuses the run, as
does a run that valgrind makes. [Effects IX](../advanced/effects-9-kernel-backstop.md#what-the-kernel-holds)
lists what the profile admits.

A binary `medaka build` makes for a native target carries the manifest of its
`main` (§7) as such a profile, and on Linux gives it to the kernel before
`main` runs and before it makes a thread of its own (`mdk_program_confine`,
`runtime/medaka_rt.c`; `compiler/driver/confine_profile.mdk` writes the
profile). An authority with no element spelling counts as the whole label,
and so does one with an element that holds a line break or a NUL or is longer
than a path.
A manifest that performs `FileRead`, `FileWrite`, `Exec` and `FileLink` whole
and names `Net` installs nothing. The temporary directory is made only for a
manifest with `Exec` or `FFI` and without `FileWrite` whole, and a binary
that cannot be given one runs without it. On a system that
cannot hold the program (not Linux, no Landlock, Landlock older than Linux
6.2, a processor other than x86-64 and 64-bit Arm, a kernel without seccomp
filters, valgrind running the program, sixteen profiles around
the program already) the binary runs with its bounds alone; `MEDAKA_CONFINE=require` in its
environment makes it refuse to run there, `MEDAKA_CONFINE=off` leaves the
profile out of one run, any other value refuses the run, and
`build --no-confine` makes a binary that carries no profile. A binary made by
another verb (`medaka test`) carries none. A binary that carries no profile
reads the variable not at all, `require` included, and one whose row grants
every label the kernel holds whole has nothing to be held to and runs under
`require` as it does without. IR kept from a build
(`--keep-ir`) carries the profile, so IR meant to be linked into another
program is built `--no-confine`.

The policy is the text its file held when the run started. `medaka test --policy`
starts a process for each file and each build, and gives them that text; none
reads the file again, so a test that writes it changes nothing for the tests
after it. Each build judges the sources it reads, internal primitives included,
so neither does a test that rewrites a module. The object a build makes lies
in the run's scratch directory, which a policy may grant a test to write
(`FileWrite = ["/tmp/*"]`), and a run that aborts is followed by another that
loads the object again. A build therefore tells the runner, over a pipe, the
entry and the digest of the object it wrote; the runner keeps them in its own
memory and hands them to each run, and a run loads only bytes with that
digest. An object written over since is refused, and nothing of it runs.

`medaka manifest --tests <file>` prints what the file's own tests perform
between them, in a manifest's form, and runs none of them. Each `test` block,
each property and each doctest example that parses is checked as a function
written after the file's text, and the manifests of those functions are joined
as the elements of one row are (§2.2), so the answer is the manifest of one
function that performs them all. It is what the file's code does in a test
run: the labels a probe adds on the verb's account (`Stdout`, `Stderr`,
`Rand`) are not in it, and neither are the tests of a module the file imports.
A property is read at the types its parameters write, and an authority that is
a parameter's own is written as the whole label, as for any function. A test
or an example that does not typecheck refuses the manifest, since leaving it
out would name less than the tests perform once it is repaired. `medaka test
--policy` judges each probe as it is about to run it, so a phase the policy
admits has run by the time a later one is refused; the manifest is how the
whole demand is read first. `test/manifest_emit_test.mdk` holds the two
together: the manifest's capabilities are a policy every phase starts under,
and one element less refuses the phase that needs it.

A property's parameter is generated, and a draw honours no bound. So no
engine makes a value whose type is written at one, on the parameter's own
type (`(s : String @FileRead "cfg/*")`), under a container, as an argument
of a type the draw builds (whether or not a field stores it), or in a field of
a constructor the draw would fill: the property fails as one whose parameter
cannot be generated, and its body, which may treat the value as within the
bound, is never run on a value outside it. A type with an `Arbitrary` instance
is made by that instance, which is checked as any function is.

Unresolved symbolic authority at a host boundary is conservatively top in its
domain, or an explicit unresolved-manifest error. It must never be omitted or
rendered as empty authority. A forcing effect cannot disappear merely because
the entry's value type is `Unit` rather than an arrow. The manifest writes an
authority still bound to a variable as the whole label, with a TOML comment
naming the variable: ``Net = true  # unresolved: authority variable `url` ``.
A policy entry narrower than the whole label reports it as `not proven`
rather than refusing it silently.

**The host is the handler.** Medaka has no in-language effect handler. Instead the
**runtime platform** is the handler: it reads `M(module)` *before loading* the
module and **grants or denies** the actual capability at the module boundary — a
plugin whose manifest says `<Net "idp.example.com/*">` is given a network endpoint
restricted to that host and *nothing else*. `main` itself carries **no upper-bound
gate** inside the language (it may declare any row, or none): `main` is the **grant
root**, and the host — not the type system — decides which of its requested
authorities to honor. The policy check `inferred ≤ policy` (does this module stay
within an allowed capability set?) is *manifest verification*, performed by the
toolchain/host against `M`, not a typing rule.

**Capability soundness (no-exfiltration).** Combining §4 and §5: if a module
type-checks with manifest `M`, then for every label `L`, every authority
it can exercise at `L` is `⊑ M(L)`. In particular a parameterized bound confines
*which* hosts/paths/resources, not merely *whether* the label is used — and the
α ⊤-fallback guarantees runtime-chosen targets cannot escape the bound. This is the
theorem the whole apparatus exists to deliver. For the file labels the native
runtime and `medaka run` extend it from strings to files: each refuses a path
that its call grant or an enclosing declared bound does not admit (§2.3), so
a named component or a runtime-chosen suffix cannot walk out of `"cfg/*"`
through `..` or a symlink, and a link the program makes cannot move a bound
it runs under (§2.3). Five edges bound that claim:

- **Check, then use.** In a built binary and under `medaka run`, on Linux and
  macOS, a file extern acts at the place it was judged at (§2.3): the walk
  holds each directory it enters, and the call is made on a name in the last
  of them, with no link followed, whether it opens a file, acts on an entry
  or asks what a file is. A symlink swapped in at any point reaches no file
  outside the bound, and nothing is made, removed or changed there. Three
  calls stand outside that. `rename` looks at whether its source is a link
  and then moves it, so a link put at that name in between is moved, inside
  the bound. A path that is judged by its canonical form (§2.3: under
  `/proc`, or a name `/dev` has for a descriptor) is opened by the path; on
  Linux the call then judges what it opened, and on macOS it compares
  nothing the kernel names. A program started under `Exec` is judged by its
  canonical path and started by that path. Under the tree evaluator on any
  system the path string is checked once and the operating system resolves
  it again to perform the operation; a symlink swapped between the two can
  escape the tree there.
  The tree evaluator and the wasm host hold no directory, so they know a
  place by its path. A component they cannot look at is not known to be
  absent, and fails the call. A place whose path is longer than the system
  reads is one: the runtime judges it, and these two fail the call.
- **The wasm target.** Its host makes the same check, for a pattern grant
  (`"cfg/*"`) as for an exact path, against the call's grant and each enclosing
  declared bound (WASM-SEMANTICS §3). The browser's in-memory file system has no
  symbolic links, and the host measures a path against Linux's `PATH_MAX` on every
  platform. Under node the file system is the real one, and the host checks a
  path and then calls by it, as the tree evaluator does.
- **Sourceless authorities.** An authority opened from an existential, and an
  instance head's index inside a method body, have no caller to supply them
  and are granted the whole domain. The escape check holds the declaration
  that reaches them to its declared row, so they are bounded by that row, not
  by the value's index.
- **`Net`.** The runtime holds a connection to the host names of the row, and
  not to the addresses they lead to (§2.3).
- **Names move within a write bound.** `rename` asks for `FileWrite` on both
  names and for nothing else. A program that may write `logs/*` and read
  `logs/mine/*` can move any file of `logs/` under `logs/mine/` and read it, so
  a read bound that lies inside a write bound does not hold against the
  program's own renames.

**A name holding a NUL.** The checker judges a whole string; a system call
reads it up to its first NUL. So every extern that hands the host a name
refuses one that holds a NUL, before it judges a grant or makes the call: a
path, a host, a program and each of its arguments are an `Err` with `EINVAL`,
`fileExists` answers `False`, and `getEnv` answers `None`.

---

## 8. Erasure and the single-meaning law

Effect rows and authority qualifiers are checked before erasure. They do not
select dictionaries or change the representation of an ordinary data value.
File confinement retains a projection of the checked authority as hidden grant
arguments and scoped declared bounds, so complete erasure of every authority
fact is not the runtime contract. The contract has three parts:

- **Single-meaning law for admitted operations.** Effect annotations do not
  change instance selection or the value computed by an operation admitted
  under both grants. Adding, tightening or removing an annotation can change
  type acceptance, the manifest and whether a grant check refuses an operation.
  Such a refusal is observable (`Err` or panic, §2.3), so unrestricted
  annotation-independent observational equivalence is not claimed. Backend
  agreement requires the same supported resource and grant semantics, not
  erasure alone.
- **Erased static proof.** Rows, qualifiers and their proof obligations do not
  become runtime dictionaries. Grant passing and enforcement do have runtime
  cost; they are the deliberate exception to erased effect checking.
- **The grant.** The authority the type checker grants a parameterized file extern
  at a call reaches the runtime as a hidden argument, for confinement only (§2.3).
  It can refuse the call, and cannot otherwise change a value a program computes.
  What a row's tail stands for at a call, for each file, `Exec` or `Net` label the
  scheme names beside that tail, reaches a declared function the same way and
  for the same purpose only (§2.3).
  The grant at a join of authorities is the union of their grants, each element
  once and the whole domain if one of them is, so a function that calls itself at a
  join of its own parameters keeps grants of a fixed size.
  The runtime checks the call's path against that grant (its α) and against
  every active closed declared row for the operation's file label. Declared
  bounds apply during the body's execution, including helper calls, and checked
  function values retain their arrow bounds for later application. The checker
  orders path elements lexically (§2.3); the runtime checks their physical
  interpretation. Both checks are necessary because a symlink can change the
  relation between a call's grant and a declared bound.

A corollary worth stating because it is easy to violate: a primitive's effect must
be a faithful upper bound of what it *actually does* at runtime. Static checking
trusts the extern catalog, while resource confinement additionally trusts the
grant elaboration and the runtime/host checks. A mis-annotated extern
(claiming a narrower row than it performs) is a soundness bug the spec cannot catch;
the extern catalog is trusted, like any FFI boundary.

---

## 9. Soundness statements (targets for a later proof/audit)

- **Effect preservation (subject reduction).** If `Γ ⊢ e : τ ! φ` and `e ⟶ e'`,
  then `Γ ⊢ e' : τ ! φ'` with `φ' ≤ φ`. Reduction never *introduces* an effect the
  type did not already permit; the row is an upper bound preserved under evaluation.
- **Effect progress / containment.** A running program performs, at each step, only
  atoms within its whole-program row. No reachable primitive performs an
  unaccounted-for label.
- **α-soundness.** For every parameterized primitive application, the runtime
  authority of the determining argument is admitted by the recorded parameter:
  `⟦e_k⟧ ∈ γ(α(e_k))`. (Over-approximation; §4.)
- **Capability confinement.** If a module type-checks with manifest `M`, every
  authority it exercises at a label `L` is `⊑ M(L)` (§7). With a host that
  honors `M`, the module cannot act outside its declared capabilities. For the
  file labels, an extern acts at the place that was checked, in a built
  binary and under `medaka run`. Under the tree evaluator and the wasm host,
  and for a program started under `Exec`, this is a statement about the path
  checked, not the file finally acted on: a symlink swapped between the
  check and the operation is outside it (§7, "Check, then use").
- **Index fidelity (effect-indexed data).** For a constructor of kind
  `Effect → Type → Type`, the index is part of the type and is checked as such:
  `F φ₁ τ̄` and `F φ₂ τ̄` are interchangeable only when `φ₁ = φ₂`. **The index is
  invariant**, not sub-effected — no direction of `≤` (§2.4) is licensed at this
  slot. Without this the index carries no guarantee at all, and every statement
  below that mentions a registered effect is vacuous.

- **Deferred discharge.** Every elimination form of an effect-indexed type that
  *runs* a registered computation charges that computation's index on its own
  latent row (§6.7). Together with index fidelity this is what makes "registered
  now, produced later" a conservation law rather than a convention: an effect
  corked into an index is uncorked into a row, never dropped. The same universal
  body judgment applies to ordinary functions and interface methods.
- **Principality.** Inference targets the `≤`-least solution in its supported
  constraint fragment, relative to the abstraction and declared contracts (§3).
  A join constraint without a principal decomposition is not solved by an
  arbitrary choice (§4.1). The host invocation summary can conservatively widen
  that result (§7), so soundness does not imply an absolutely minimal manifest.
- **Coherence with erasure.** Under §8, rows do not select implementations or
  change values computed by operations admitted under both grants. Type
  acceptance, manifests and runtime confinement refusals can differ.

---

## 10. How to read the conformance gaps against this spec

Not the audit (separate document), but the lens. Each anticipated shortfall maps to
a clause:

- **Parameter domain coverage** → §2.1: the spec defines the `Unit/Prefix/Set/
  Product` family; an implementation realizing only `Unit + Prefix` is *domain-
  incomplete*, inexpressive but not unsound. Suspect any `<L {…}>`/structured-param
  surface that fails to parse.
- **α precision** → §4: an abstraction weaker than the idealized table
  (missing let/`if`/`match` propagation, no interprocedural recovery) is sound but
  *over-rejects*. Suspect a pinned-bound program refused where the spec's α would
  accept (a `let`-bound or branch-joined literal authority collapsing to `⊤`).
- **Manifest realization** → §7: the verified row is the deliverable; if no
  toolchain path extracts/emits/verifies `M` on the canonical binary, the headline
  capability feature is unreachable even though the *typing* is sound. Suspect a
  policy/manifest command stranded on a non-canonical tool, or one checking labels
  but not parameters.
- **Effect-poly / data-effect threading** → §6: the `<e>` on combinators and the
  `Effect`-kinded data parameter must generalize and instantiate as HM-for-effects.
  Suspect a combinator that fixes a concrete label where the spec demands a variable.
- **Declared kinds** → §6.1–§6.5: a parameter's kind is *written* on the head, and
  only the `Type`-versus-arrow structure is still inferred (§6.3). An
  implementation that infers `Effect`-kindedness from a field's effect tail, or
  from slot co-occurrence in a method signature, is running the retired rule of
  §6.8 — suspect a declaration whose kind changes when an unrelated method is added
  or removed, and a parameter that is an effect index one level down being inferred
  `Type`.
- **Index fidelity and deferred discharge** → §6.7, §9: the `Effect`-kinded
  argument slot must be checked at unification like any other, and an eliminator
  that runs a registered computation must charge its index. Suspect a value of
  `F <IO> τ` accepted where `F ⟨ ⟩ τ` is demanded — the *value* slot being checked
  is not evidence that the index slot is, and an ordinary type accepted in the
  index slot (`F Int τ` read as `F ⟨ ⟩ τ`) is the same gap seen from the other
  side. Agreement between engines does not establish this property: both can
  execute the same incorrectly accepted program.
- **Erasure / backend agreement** → §8: any divergence in result (not just
  acceptance) between evaluators traceable to effects violates the single-meaning law.
- **`main` policy** → §7: a *language-internal* upper-bound gate on `main` would be a
  spec deviation in the *opposite* direction — `main` is the grant root; bounding is
  the host's job, not the type system's.

---

## 11. Implementation conformance

The [2026-07-30 enforcement census](archive/EFFECTS-ENFORCEMENT-2026-07-30.md)
is historical, not an up-to-date map of the checker. It described the previous
shape guards and string-hole model; it does not establish the universal
checking and named-authority contract above.

The active migration and its explicit completed/remaining work are recorded in
[Effects within the typechecker](../../compiler/EFFECTS-ARCHITECTURE.md).
The named-authority checkpoint there implements §4.1's named arrows, qualified
values, resolved label identity, the abstraction `α`, the scoped authority
solver and publication. Residual schemes and delayed joins (§4.1, §6.8) are
implemented for inferred bindings (the residual-scheme checkpoint there); a
residual obligation over a variable no scope owns (a binding the value
restriction keeps monomorphic) is still decided over the module, and a
written signature states a residual only as a binder's bound (§4.1). Qualified data fields, constructor
proof sources, carrying and authority-indexed existentials are implemented
(the data-half and close-out checkpoints there). No conformance claim may turn a pending proof into success or
describe the whole effects system as laundering-free while a known channel
remains. Issue status belongs in the issue tracker; the archived observations
explain counterexamples but are not a live backlog.

---

## References

- D. K. Gifford, J. M. Lucassen. *Integrating Functional and Imperative
  Programming.* LFP 1986. / J. M. Lucassen, D. K. Gifford. *Polymorphic Effect
  Systems.* POPL 1988. (Effects as a third judgment component; effect variables.)
- J.-P. Talpin, P. Jouvelot. *The Type and Effect Discipline.* Information and
  Computation, 1994. (Effect inference, generalization, the value restriction.)
- D. Leijen. *Koka: Programming with Row-Polymorphic Effect Types.* MSFP 2014.
  (Row-polymorphic effects; the `<labels ∣ μ>` row and its unification.)
- J. I. Brachthäuser, P. Schuster, K. Ostermann. *Effects as Capabilities.* OOPSLA
  2020. (Effects as the requirement of an ambient capability; the boundary as grantor.)
- M. S. Miller. *Robust Composition* (object-capability model). (Authority as
  unforgeable, confined at boundaries — the "host is the handler" stance.)
- P. Cousot, R. Cousot. *Abstract Interpretation.* POPL 1977. (The α/γ Galois
  connection; sound over-approximation — the discipline §4's parameter analysis obeys.)
- S. Katsumata. *Parametric Effect Monads and Semantics of Effect Systems.* POPL
  2014. (Graded monads — monads indexed by an ordered monoid of effects; §6's
  graded interfaces instantiate the monoid to the row join.)
- D. Orchard, T. Petricek, A. Mycroft. *The semantic marriage of monads and
  effects.* / Orchard et al., *Granule.* (Grading in practice: index algebras
  tracked through composition, kept out of the term semantics — the erasure
  stance §6's graded interfaces inherit.)
