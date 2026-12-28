# Effects VII: Reference and Open Edges

This chapter is the lookup page for the topic: every spelling on one table, the
diagnostics you are likely to meet and where they are explained, and the places
where the system is known not to express something yet.

## Spellings

| Written | Meaning | Chapter |
|---|---|---|
| `f : A -> B` | pure function, the row is `<>` | [I](effects-1-rows.md) |
| `f : A -> <IO> B` | may perform any of the twelve host labels | [I](effects-1-rows.md) |
| `f : A -> <Stdout, Clock> B` | may perform exactly those labels | [I](effects-1-rows.md) |
| `v : Int`, `v : <> Int` | a top-level value, which is computed purely: one whose computation performs an effect is refused | [I](effects-1-rows.md) |
| `main : <Stdout> Unit` | the entry, the one value that may carry a row | [I](effects-1-rows.md) |
| `f : (a -> <e> b) -> <e> b` | performs whatever the callback performs | [II](effects-2-polymorphism.md) |
| `f : … -> <Stdout \| e> b` | `Stdout`, plus the callback's row | [II](effects-2-polymorphism.md) |
| `f : … -> <e \| e2> b` | the join of two independent rows | [II](effects-2-polymorphism.md) |
| `effect Audit` | declare an atomic label | [III](effects-3-labels.md) |
| `export effect Audit` | declare and export one | [III](effects-3-labels.md) |
| `extern f : A -> <FFI "c"> B` | a foreign call; `FFI` is mandatory | [III](effects-3-labels.md) |
| `extern f : A -> <FFI "c/libm"> B` | a foreign call, naming the library | [III](effects-3-labels.md) |
| `effect Store Prefix` | a label whose parameter is a path or host | [IV](effects-4-authority.md) |
| `effect Var Set` | a label whose parameter is a set of names | [IV](effects-4-authority.md) |
| `effect Http Product (Host : Prefix, Method : Set)` | a label with axes | [IV](effects-4-authority.md) |
| `<Store>` | the whole domain | [IV](effects-4-authority.md) |
| `<Store "cfg/*">` | a pattern: everything under `cfg/` | [IV](effects-4-authority.md) |
| `<Store "cfg/app.toml">` | an exact element: that path only | [IV](effects-4-authority.md) |
| `<Store "cfg/*", Store "data/*">` | either subtree, never their common prefix | [IV](effects-4-authority.md) |
| `<Var {"HOME", "PATH"}>` | a set element | [IV](effects-4-authority.md) |
| `<Http Host="a.com/*" Method={"GET"}>` | a product element; an unwritten axis is its whole axis | [IV](effects-4-authority.md) |
| `(path : String) -> <Store path> B` | a named argument; the caller's path is the authority | [IV](effects-4-authority.md) |
| `(dir : String @Store) -> String @dir` | a named argument with its domain written; charges nothing | [IV](effects-4-authority.md) |
| `(dir : String @Store*) -> String @dir` | a pattern-ranging named argument; `dir ++ x` stays within `dir` (under a path label, when `x` begins with `/`) | [IV](effects-4-authority.md#pattern-ranging-binders) |
| `String @p` | a string known to lie within `p` | [IV](effects-4-authority.md) |
| `String @(a \| b)` | a string within either authority | [IV](effects-4-authority.md) |
| `v : String @"cfg/*"` | a value within a written bound; a use carries the bound | [IV](effects-4-authority.md) |
| `v : String @FileRead "cfg/*"` | the same, the literal read as a path (`@Exec "git"`: as a program name) | [IV](effects-4-authority.md) |
| `(a : String @FileRead "cfg/*") -> String @a` | a binder with a bound: the body may assume it, a use must meet it | [IV](effects-4-authority.md) |
| `(a <= d) => …` | a relation between two authorities, which `check` prints on an unsigned binding | [IV](effects-4-authority.md) |
| `data H (p : Authority Store) = H (String @p)` | a type indexed by an authority | [V](effects-5-data.md) |
| `data DataDir (d : Authority Store*) = DataDir (String @d)` | an index that ranges over patterns; a bare `d` in a signature takes that range | [V](effects-5-data.md) |
| `H path` / `H p` / `H "cfg/*"` / `H *` | index forms: named argument, variable, literal, whole domain | [V](effects-5-data.md) |
| `data Any = Any (p : Authority Store) (H p)` | an existential index | [V](effects-5-data.md) |
| `extern data Socket (h : Authority Net)` | an opaque indexed type produced only by the runtime | [V](effects-5-data.md) |
| `data Job (e : Effect) a = …` | a type indexed by a row | [VI](effects-6-indexed.md) |
| `Job <> a` / `Job <Stdout> a` | a written index | [VI](effects-6-indexed.md) |
| `Job (e \| e2) a` | a joined index | [VI](effects-6-indexed.md) |

## Commands

| Command | What it shows |
|---|---|
| `medaka check file.mdk` | the inferred scheme, row included, of every top-level binding |
| `medaka manifest file.mdk [--fn name]` | the entry's verified capability row as TOML, and on standard error a `note:` for each grant that hands authority on |
| `medaka manifest file.mdk --tests` | what the file's own `test` blocks, properties and doctest examples perform between them, as TOML; none is run |
| `medaka check-policy file.mdk --fn name --allow L1,L2,…` | accept or reject against a list of labels, each granted whole |
| `medaka check-policy file.mdk --fn name --policy policy.toml` | accept or reject against a policy file, which may grant values |
| `--target <profile>` on either | reads the row under that [target profile](engines-and-targets.md), whose labels a written `IO` stands for, in place of the one `medaka.toml` names |
| `medaka run --policy policy.toml file.mdk` | run the program only if the row of `main` fits the policy file ([Engines and targets](engines-and-targets.md#running-under-a-policy)) |

## Diagnostics

The first words of each message, and where the rule behind it is explained.

| Message begins | Rule | Chapter |
|---|---|---|
| `performs <…> where only <…> is allowed` | a body, alias, stored value, or index exceeds its bound | [I](effects-1-rows.md), [II](effects-2-polymorphism.md), [VI](effects-6-indexed.md) |
| `` `…` performs <…> on a caller-chosen row <e> `` | a declared effect variable is rigid | [II](effects-2-polymorphism.md) |
| `` `…` runs the caller-chosen row <e> where only <…> is allowed `` | a callback is applied under a pure arrow | [II](effects-2-polymorphism.md) |
| `this statement's value (…) is discarded` | a non-`Unit` statement | [I](effects-1-rows.md) |
| `` unknown effect `…` `` | a label nobody declared | [III](effects-3-labels.md) |
| `` ambiguous effect label: `…` is declared by both … `` | two modules' labels with one spelling in scope | [III](effects-3-labels.md) |
| `` foreign declaration `…` does not name the `FFI` effect `` | an `extern` without `FFI` | [III](effects-3-labels.md) |
| `invalid effect parameter on <…>` | a written element the domain refuses: an empty element, or more than 16 members | [IV](effects-4-authority.md) |
| `` `…` reaches "…" where only … is admitted `` | a body under a named authority reaches a value it did not derive from it | [IV](effects-4-authority.md) |
| `` `…` reaches … where its declared bound admits only … `` | a returned value, constructor or existential exceeds a written bound | [IV](effects-4-authority.md), [V](effects-5-data.md) |
| `` the qualifier names `…`, but no binder domain, effect atom or index in this signature gives it a domain `` | a qualifier with no domain | [IV](effects-4-authority.md) |
| `` `…` is used as an authority, but … `` | the name is no argument of the signature itself, or is one of a field's type | [IV](effects-4-authority.md), [V](effects-5-data.md) |
| `` `…` needs "…" to lie within "…" here `` | a use violates a relation the binding's inferred type carries | [IV](effects-4-authority.md) |
| `authority index mismatch` | an authority index is invariant, and an index row must cover each atom its tail cannot take | [V](effects-5-data.md), [VI](effects-6-indexed.md) |
| `` `"…"` is an exact element of `…`, but it fills an `Authority …*` slot `` | a written exact element where only a pattern goes | [V](effects-5-data.md) |
| `` `…` ranges over every authority of `…`, but it fills an `Authority …*` slot `` | a binder without the `*` fills a pattern slot | [IV](effects-4-authority.md#pattern-ranging-binders), [V](effects-5-data.md) |
| `` `…*` ranges over patterns, but `…` is not a `Prefix` domain `` | a `*` on a `Set` label, or a `Product` whose first axis is a `Set` | [IV](effects-4-authority.md#pattern-ranging-binders) |
| `` a pattern-ranging `Authority L*` index is equated with … `` | an index equality with an exact element | [V](effects-5-data.md) |
| `effect index mismatch` | an effect index is invariant | [VI](effects-6-indexed.md) |
| `` this pattern opens the existential authority `…` `` | only a clause or arm can open one | [V](effects-5-data.md) |
| `` constructor `…` of public type `…` carries its authority parameter `…` in no field `` | a `public export data` constructor that proves nothing | [V](effects-5-data.md) |
| `` type parameter `…` of `…` is used as an effect row, but its head does not declare it one `` | `(e : Effect)` is missing | [VI](effects-6-indexed.md) |

## Open edges

These are the places where the current compiler does not yet express something
the design intends, where it is stricter than it needs to be, or where a
guarantee stops short. Where an issue is filed, its number is the thing to
search for.

- **A name that changes while a file call is made.** A file call walks
  beneath the granted directory and acts where the walk ends, on one name in
  a directory it holds, so nothing swapped in between moves it. That covers
  the calls that open a file, the calls that act on a directory entry and
  the calls that ask what a file is. `rename` still looks at its source and
  then moves it, and a path under `/proc` is still opened by its path. Under
  the tree evaluator every call checks a path and then uses it, and a
  symlink swapped between the two can escape the granted tree.
  [#3585](https://github.com/MedakaLang/medaka/issues/3585)
- **A bound is read when its function is entered.** A program cannot move a
  bound it is running under by putting a link at a name the bound is spelled
  through. A function called again reads its bound again, so one that planted
  such a link on an earlier call is bounded by what the link then names, and by
  the bounds around it. Planting one takes `FileLink`; without it, a program
  can only change a host-made relative link by renaming the directory that
  holds it.
- **Names move within a write bound.** `rename` needs `FileWrite` on both names
  alone, so a read bound that lies inside a write bound does not hold against
  the program's own renames.
- **The wasm host confines a file operation as native does, with four
  differences.** A pattern grant such as `"cfg/*"` builds for
  `medaka build --target wasm`, and the host checks each path, compared as
  bytes, against the grant the call writes and against each declared bound it
  runs under. The whole domain and exact paths build, and so does a wrapper such
  as `fs.readLines` or `fs.isFile`, which only passes on the grant its caller writes.
  The differences: the browser's in-memory file system has no symbolic links,
  and the host measures paths against Linux's 4096-byte `PATH_MAX`, where a
  native build on macOS has 1024. Under node the host checks a path and then
  calls by it, as the tree evaluator does, so a symlink swapped between the
  two can escape there. And the host and the tree evaluator know a place by
  its path, so where a short path leads, through links, to a place whose own
  path is longer than the system reads, they fail the call, and a native
  build judges it.
- **An opened existential or an instance head's index grants the whole
  domain.** Neither has a caller to supply an authority. The declaration that
  reaches one is held to its declared row, which is the bound, rather than the
  value's index. This is the rule, not a gap waiting on a fix.
- **A `Net` bound holds of names, not of addresses.** The runtime checks the
  host before it looks it up, in lower case and without a final dot. Which
  address the name leads to is not checked. A URL given to `fetchText` is checked
  as it is written, and a redirect is followed only when the `Net` authority
  leaves no URL out. An IPv4 address is written as four decimal numbers: the
  socket calls and `fetchText` refuse `127.1`, `010.0.0.1` and the other
  spellings a resolver or a URL parser would read as an IPv4 address. An IPv6
  address is judged as it is written, one that holds an IPv4 address included.
- **An `Exec` bound says which program file starts, and nothing about what it
  does.** The runtime checks the real file, after the `PATH` search and with
  links resolved. Under `medaka run --policy` and in a built binary on Linux
  the kernel holds the started program to the run's own bounds
  ([IX](effects-9-kernel-backstop.md)); elsewhere it is not confined. A file
  that something else replaces between the check and the start is not caught.
  [#3585](https://github.com/MedakaLang/medaka/issues/3585)

[What the Check Guarantees](effects-8-threat-model.md) lists these beside what
the system does guarantee, and is the page to read before relying on a row.

- **There is no written syntax for a relation between two authorities.** A
  binding whose inferred type carries a context such as `(a <= d) =>` (the
  relation the compiler kept, see chapter IV) must stay unsigned. A bound on
  one binder is written on the binder, `(a : String @FileRead "cfg/*")`.
  [#3566](https://github.com/MedakaLang/medaka/issues/3566)
- **A recursive group shares a relation only whole.** Mutually recursive functions
  over a captured handle keep its relation when every one of them that mentions an
  authority of it mentions all of them. Otherwise the group is refused where one
  function would be accepted.

## Further reading

- [`docs/spec/EFFECTS-SEMANTICS.md`](../spec/EFFECTS-SEMANTICS.md): the
  specification this topic is an introduction to. It describes the intended
  system rather than the current binary, so where it says more than this topic
  does, check the claim against `medaka check` before relying on it.
- [`docs/spec/SYNTAX.md`](../spec/SYNTAX.md): the accepted spellings, including
  the ones this topic did not need.
- [`docs/design/CAPABILITY-EFFECTS.md`](../design/CAPABILITY-EFFECTS.md) and
  [`docs/design/CAPABILITY-PLATFORM.md`](../design/CAPABILITY-PLATFORM.md): why
  the system exists, and what a host that consumes a manifest looks like.
- [Chapter 7 of the guide](../guide/07-effects-and-io.md): where this topic
  started.
