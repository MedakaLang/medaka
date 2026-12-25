# Iteration: one fold interface and one lazy sequence

Status: design note, 2026-12-01. The `seq` surface of section 9 and the `Map`/`Set` lockstep `Eq` and `Ord` are built (sprint `stdlib-seq`, `MedakaLang/medaka#5551`); the `deque`, `heap` and `nonempty` adapters and D1's `foldLines` are not. It is unit D2 of
[`STDLIB-ROADMAP.md`](STDLIB-ROADMAP.md) and answers `MedakaLang/medaka#4513`
(iteration protocol). Val ruled its two questions on 2026-12-01 (section 10); the other
decisions in it were adopted under decision triage and each can be overturned in one
line. The stdlib names of section 9 went through the surface review on the same day and
were approved with three changes (section 9).

Measured at GitLab `main` `0247a1cc71` on the build box. The probe programs, scripts and
raw outputs are filed as the performance report
[`archive/perf/2026-12-01-iteration-protocol.N6DJao`](../../archive/perf/2026-12-01-iteration-protocol.N6DJao/).
Below, a path that begins `facts/`, `out/`, `pipeline/`, `lockstep/` or `stubs/`, and
`precedent_sources.md`, is relative to that directory. Probes are filed as `*.mdk.txt` and
scripts as `*.sh.txt`, so that no gate reads them as source or as a test. Each number
below names the file that produced it.

## 1. The problem

The library has one iteration interface, `Foldable`, whose methods run a loop the
container owns: `fold`, `foldRight`, `foldMap`, `toList`, and `foldUntil`, the left fold
that can stop early (`stdlib/core.mdk:1548`). It has one lazy type, `seq.Seq a`
(`stdlib/seq.mdk:14`), a pure thunk sequence with ten names when this note was written (22 now), which nothing outside
`grapheme.lazySplit` and the tests uses. Five programs show where that stops.

**A lockstep walk of two maps.** A fold drives one container; nothing can advance two in
turn. So the library's own `Eq (Map k v)` builds both entry lists and compares those
(`stdlib/map.mdk:930`), and `Ord (Map k v)`, `Eq (Set a)`, `Ord (Set a)` and
`Eq (Deque a)` do the same (`map.mdk:937`, `set.mdk:585`, `set.mdk:592`,
`deque.mdk:165`). Two maps of 10^6 entries whose first keys differ allocate 128 MB to
answer `False` (section 7, table 2). A user who wants `sameKeys a b` writes
`zip (M.keys a) (M.keys b)`, with the same cost.

**Early exit.** This works today: `find`, `any`, `all` and `elem` are written over
`foldUntil` and stop at the first decisive element on every container
(`facts/f_early_exit.mdk.txt`: one predicate call for a hit on the first element of a
`List`, `Array`, `Map`, `Vector`, `Heap` and `Deque` of 100,000 elements). What is left
is a cost, not a capability: `Deque` has no `foldUntil` override, so a hit on its first
element still allocates the whole `toList` (3,598,976 bytes at 10^5 on native, 36 bytes
per element). `takeWhile` and `dropWhile` exist only on `List`.

**A string cursor.** Built already: `string.StrCursor`, `startCursor`, `nextChar`,
`sliceBetween` (`stdlib/string.mdk:1357`), ruled by Val on 2026-10-26 on
`MedakaLang/medaka#4490` (String cursor) as "an opaque, iterator-shaped String cursor,
built now (not waiting for [`MedakaLang/medaka#4513` (iteration protocol)])", with the note that if the iteration protocol rules
yes "this becomes the String instance with no API change". What waits on D2 is only
how the cursor meets the rest of the library: there is no `chars : String -> Seq Char`.

**An infinite or unfolding source.** `seq.unfold` makes one, and `seq.take`,
`seq.filter` and `seq.find` consume it. When this note was written, everything else in
B8 was missing (`iterate`, `repeat`, `cycle`, `range`, `zip`, `scan`, …); it is built now. An effectful source cannot be a `Seq` at
all: `S.unfold` takes `s -> Option (a, s)`, so a step that reads standard input is
rejected, `performs <Stdin> where only <> is allowed`
(`facts/f_pure_seq_effect.mdk.txt`). That is where D1's open question lands: whether
`lines` over a byte source returns a fold or a lazy sequence.

**A fused pipeline.** `sum (filter p (map f xs))` allocates a list per stage
(80 bytes per element on native for two stages over a range, section 7). The lint
`MedakaLang/medaka#4500` (fuse-list-pipeline) rewrites the common shapes by hand. The
issue for D2 says "a lazy iterator pipeline allocates none". On today's compiler that
is false: every lazy encoding measured allocates more per element than the list
pipeline (section 7, table 1).

## 2. What the language allows

Four facts about Medaka decide more of this than any precedent does. Each was probed.

1. **No existential types and no rank-2 types.** `SYNTAX.md` has existential binders
   for authorities only. Rust's `Iterator` hides each adaptor's state behind an
   associated type and Haskell's stream fusion hides it behind `forall s`; Medaka can do
   neither. An external iterator is either a type that spells its state
   (`Iter s a`, `MapIt (FilterIt RangeIt) …`) or a closure (`Seq a`). Likewise a
   "reducible" value polymorphic in its accumulator, Clojure's reducers, cannot be
   stored.
2. **Effects are typed, and a row in a type argument is invariant**
   (`MedakaLang/medaka#1094` (row argument invariance)). An effectful sequence needs the
   row in its type, `Seq (e : Effect) a`, in the shape of `Async (e : Effect) a`
   (`stdlib/async.mdk:78`). Probed in `facts/f_effect_seq.mdk.txt` and
   `facts/rows/`: such a type checks; a pure source has a free row and is usable in
   pure code; zipping a pure and a `<Stdin>` source checks at `<Stdin>`; a pure
   consumer of a `<Stdin>` source is rejected. Two traps:
   - A source with an open row must be a function (`stdinLines : Unit -> Seq <Stdin | e> String`).
     Written as a top-level value built by an application it is not generalised, and
     every consumer is rejected with "runs the caller-chosen row"
     (`facts/rows/r1_value_open_consumer_open.mdk.txt`; the same type on a constructor
     application, `facts/rows/x1_box_value_open_row.mdk.txt`, checks). Consistent with the value
     restriction as written; the cause is not traced further.
   - An effect-indexed sequence cannot be `Foldable`. `impl Foldable (ESeq e)` is
     rejected, soundly: `fold` would run the sequence's row on the caller's
     (`facts/f_seq_foldable.mdk.txt`). `impl Foldable (ESeq <>)` cannot be written: an
     instance head takes no row (`facts/f_seq_foldable_pure.mdk.txt`, "the row <> is
     written at a type-argument position that is not row-kinded"). A pure `Seq a` is
     `Foldable` with no difficulty, and `find` and `any` then terminate on an infinite
     sequence on all three engines (`facts/f_pureseq_foldable.mdk.txt`).
3. **`medaka run` has no tail calls and stops at 25,000 frames.** A tail-recursive
   loop over 24,000 elements completes; over 25,000 it stops with `E-STACK-OVERFLOW`
   (`out/facts/wall.txt`). Every hand-written `next` loop, every list `fold` and
   every reduce source hits it at 10^5. `seq.fold` and `seq.filter` are written in
   chunks for this reason (`seq.mdk:125-182`) and are the only pipeline that completes
   10^6 elements under `run` (section 7). The VM, native and Wasm complete every probe
   at 10^6. The interpreter epic `MedakaLang/medaka#4811` (interpreter re-architecture)
   makes proper tail calls a guarantee on every engine (its D11), so the wall is
   transitional, but the library carries the chunked form until it falls.
4. **Every per-element closure call of an adaptor chain stays a call.** A single fold
   given a literal lambda is specialised in a native build; a chain of adaptors that each
   hold a function is not. Val ruled on 2026-11-28 that this cost is the optimizer's, not the
   library's. Rust's iterators are free because monomorphisation and inlining remove
   the adaptors; nothing here does that yet, and no encoding below fuses.

## 3. Precedent

Sources read on 2026-12-01 are listed in `precedent_sources.md` with the quoted
lines. Rows marked *memory* were not re-read this session.

| Language | Mechanism | Cost | How its community regards it | What transfers to Medaka |
|---|---|---|---|---|
| Rust | `Iterator`: external, `next(&mut self) -> Option<Item>`, an associated `Item`, adaptors as structs (`Map<I, F>`), `IntoIterator` for `for`, `DoubleEndedIterator`, `ExactSizeIterator`. Internal iteration as an override point: `try_fold`, `fold`, `for_each` | Zero after monomorphisation and inlining. The docs say `for_each` "may also be faster than a loop, because it will use internal iteration on adapters like `Chain`" | The most praised part of the library. Worked around: `Try` is still unstable (`try_trait_v2`), so a user cannot override `try_fold` on stable; `AsyncIterator` is unstable and the ecosystem uses `futures::Stream`; lending iterators needed GATs and are still outside `std` (*memory*); hand-written iterators need a state struct, which `gen` blocks are meant to remove (*memory*) | The split itself: external for composition, internal as the fast path. Not the encoding: no associated types, no mutation of `self`, no monomorphisation of closures (fact 4). Measured below: the Rust shape is the slowest external form here |
| OCaml | `Seq`: `type 'a t = unit -> 'a node`, `Nil \| Cons of 'a * 'a t`, since 4.07. Each container exports `to_seq`, `to_seq_from`, `of_seq`, `add_seq`; no interface (no typeclasses). 4.14 added about forty functions (`take`, `drop`, `take_while`, `zip`, `iterate`, `repeat`, `cycle`, `scan`, `equal`, `compare`, `memoize`, `once`, …). `Map.equal` and `Map.compare` walk two trees in lockstep with a private enumeration (*memory*) | A closure and a cell per element; slower than internal iteration (the third-party `Iter`, `('a -> unit) -> unit`, is the fast one and cannot zip) (*memory*) | Accepted as the interchange type; the 4.14 additions were the community's long-requested batteries. The regret is ephemeral versus persistent: the manual now defines both ("persistent, which means that the sequence can be used as many times as desired") and adds `once` and `Forced_twice` to catch a second traversal of an ephemeral one. The older `Stream` is gone from the 5.2 library index (its deprecation date is not verified) | Nearly all of it. Strict, persistent values, closures, no existentials: `seq.mdk` is already this type. The ephemeral trap is sharper here only if `Seq` carries effects (section 6) |
| Haskell | `Foldable`/`Traversable`; laziness makes `foldr` an early-exit walk and the list itself an external iterator. GHC fuses `foldr`/`build`; `vector` fuses streams `Stream m a` with `Step = Yield a s \| Skip s \| Done` over a hidden state. `conduit`, `pipes`, `streaming` for effectful streams (*memory*) | Free when fusion fires; a cliff when it does not | Foldable in the Prelude (`length (1, 2) == 1`) was contested (*memory*). Fusion is regarded as fragile, dependent on inlining phases (*memory*). The three streaming libraries are the cited regret: base never settled effectful iteration, and lazy I/O is regarded as a mistake | `Foldable` itself (already here). Not laziness, not rewrite-rule fusion. The lesson of the streaming libraries: an effectful stream is a type indexed by its effect, not a pure list read lazily |
| Elixir | `Enumerable.reduce/3` with the accumulator tagged `:cont`, `:halt` or `:suspend`, returning `:done`, `:halted` or `:suspended` with a continuation; `Stream` builds lazy enumerables as reduce functions | A function call per element per stage | Liked. Suspension exists for interleaving: "Enum.zip/2 uses suspension". Reduce-first also lets a source such as `File.stream!` close its file when the consumer halts (*memory*) | `foldUntil` is `reduce` without `:suspend`. Suspension in a language with no mutation and no coroutines returns the rest of the walk as a closure, which is `Seq`'s `next` under another name |
| Clojure | Lazy seqs realised in chunks of 32; reducers; transducers (step-function transformers, independent of the source) (*memory*) | Transducers allocate no intermediate sequence | Transducers are praised for speed and criticised for complexity: stateful ones hold a `volatile!` (*memory*) | Transducers type-check here at a fixed accumulator (`stubs/option_c.mdk.txt`); stateful ones (`dropping`, `indexing`) need a `Ref`; `zip` has no transducer |
| Swift | `Sequence` (`makeIterator`), `IteratorProtocol` (`mutating next`), `Collection` for multi-pass, `.lazy` views (*memory*) | Specialised generics | `Sequence` "may be destructively consumed" is a documented wart: the single-pass versus multi-pass ambiguity, OCaml's again (*memory*) | The warning only |
| Scala | `Iterator` (single use), `View` (re-evaluated), `LazyList` (memoised) | Boxed | 2.13 deprecated `Stream` for `LazyList`, "which is fully lazy", instead of "Stream (which has a lazy tail only)". The single-use `Iterator` is a known trap (*memory*) | Keep one lazy type, persistent by default |
| Python | `__iter__`/`__next__`, `StopIteration`, generators, `itertools` (*memory*) | Generators make every iterator cheap to write | Central and praised; PEP 479 repaired `StopIteration` leaking out of generators (*memory*) | Not generators: Medaka has none |
| Koka, OCaml 5 | Iteration as an effect with a handler; OCaml 5 turns any `iter` into a `Seq` through an effect (*memory*) | A continuation capture per element | Elegant, young | Not available: Medaka's effects are capability rows, not handlers |
| Gleam | Had `gleam/iterator`; deprecated it in stdlib v0.44.0 "in favour of the `gleam_yielder` package" and removed it in v0.50.0; the package says it left "due not being commonly useful" | | A small typed functional library judged a lazy iterator not worth its place | Evidence for option A: lists cover most code |

What the survey settles. Every mature library that has an external iterator also has
an internal fast path (Rust's `try_fold`, Elixir's reduce, OCaml's `iter`), so
`Foldable` stays whatever else happens. No library without monomorphisation or
rewrite rules gets fusion for free. Every library with a lazy external type has met the
persistent-versus-single-use question and regrets having left it implicit. What the
survey does not settle is whether a strict, typed functional library needs the
external half at all: OCaml added it late and is glad, Gleam removed it and is glad.

## 4. The options

Signatures below are from `stubs/`, each file checked with
`MEDAKA_STRICT=1 medaka check` (outputs in `out/check_*.txt`).

### A. No new protocol

`Foldable` with `foldUntil` is the only iteration interface. `seq.Seq a` stays a pure,
persistent lazy sequence, gains the B8 names, and stays unconnected to the containers.
(`stubs/option_a.mdk.txt`, checks.)

```medaka-nocheck: signatures from stubs/option_a.mdk.txt, checked there
drop      : Int -> Seq a -> Seq a
takeWhile : (a -> Bool) -> Seq a -> Seq a
dropWhile : (a -> Bool) -> Seq a -> Seq a
zip       : Seq a -> Seq b -> Seq (a, b)
append    : Seq a -> Seq a -> Seq a
flatMap   : (a -> Seq b) -> Seq a -> Seq b
iterate   : (a -> a) -> a -> Seq a
repeat    : a -> Seq a
cycle     : Seq a -> Seq a
range     : Int -> Int -> Seq Int
chunks    : Int -> Seq a -> Seq (Array a)
indexed   : Seq a -> Seq (Int, a)
scan      : (b -> a -> b) -> b -> Seq a -> Seq b
```

- String cursor: unchanged; `S.unfold nextChar (startCursor s)` gives a character
  sequence with no new name.
- Lockstep: `zip (M.entries a) (M.entries b)`, two full lists.
- Effectful sources: none; D1's `lines` is a fold.

### B. A `next`-style external iterator beside `Foldable`

Three encodings were written; only the first is a candidate.

**B1, OCaml's shape.** `Seq a` is the one external iterator type. Each container module
exports a `toSeq` (and `toSeqFrom` for the ordered ones), as OCaml's do. `Seq` gets a
`Foldable` instance, so `sum`, `find`, `any`, `elem`, `length` and `maximum` work on
it. B8's names are A's signatures. (`stubs/option_a.mdk.txt` for the names,
`lockstep/l_seq.mdk.txt` for `map.toSeq`, `facts/f_pureseq_foldable.mdk.txt` for the
instance; all check and run.)

```medaka-nocheck: the additions B1 makes to option A's names, from the checked probes cited above
map.toSeq      : Map k v -> Seq (k, v)
map.toSeqFrom  : Ord k => k -> Map k v -> Seq (k, v)
set.toSeq      : Set a -> Seq a
string.chars   : String -> Seq Char            -- S.unfold nextChar (startCursor s)
impl Foldable Seq
```

- String cursor: becomes the state of `string.chars`, with no change to its API, as the
  ruling on `MedakaLang/medaka#4490` (String cursor) anticipated.
- Lockstep: `sameKeys a b` walks `map.toSeq a` and `map.toSeq b` with `next`. When the
  first keys differ it allocates nothing that grows with the maps (table 2).
- `toSeq` is a free function per module, not an interface method. An interface is
  possible and sound: `interface IntoSeq t where toSeq : t a -> Seq e a` checks, and an
  impl that performs an effect inside the sequence is rejected
  (`stubs/option_b_iface.mdk.txt`, `facts/f_iface_row_launder.mdk.txt`). The
  pure-result spelling `toSeq : t a -> Seq <> a` checks but cannot then be zipped with
  an effectful sequence (`stubs/option_b_iface_2.mdk.txt`, row invariance). Nothing in
  the tree would call the interface generically today.

**B1e, the same with an effect row**, `Seq (e : Effect) a`: every signature above gains
`e`, and every callback gains `<e>` (`stubs/option_b.mdk.txt`, checks):

```medaka-nocheck: signatures from stubs/option_b.mdk.txt, checked there
next      : Seq e a -> <e> Option (a, Seq e a)
takeWhile : (a -> <e> Bool) -> Seq e a -> Seq e a
zip       : Seq e a -> Seq e b -> Seq e (a, b)
iterate   : (a -> <e> a) -> a -> Seq e a
range     : Int -> Int -> Seq e Int
chars     : String -> Seq e Char
stdinLines : Unit -> Seq <Stdin | e> String
```

It carries D1's sources and loses the `Foldable` instance (section 2, fact 2), so
`seq` would re-export its own `fold`, `find`, `any`, `length`, and a `Seq` would not be
accepted where a `Foldable t` is.

**B2, Rust's shape.** `interface Iterator i a where next : i -> Option (a, i)`, with a
type and an `impl … requires Iterator i a` per adaptor (`pipeline/t_vb_iface.mdk.txt`).
It checks (`sumIt : Iterator a Int => a -> Int` is inferred), but every pipeline's type
spells its chain, every B8 name is a type plus an impl plus a function, and it measured
slowest of the external forms (612 instructions and 200 bytes per element against B1's
step form at 428 and 120). Its reason to exist in Rust, monomorphisation, is absent.

**B3, stream fusion's shape without the existential**, `data Iter s a = Iter (s -> Option (a, s)) s`
(`pipeline/t_vb_step.mdk.txt`). Checks and runs; the state type leaks into every
signature (`zip : Iter s a -> Iter t b -> Iter (s, t) (a, b)`), and it cannot be stored
in a list of sources of different shapes. It is a measurement baseline, not a surface.

### C. Reduce with control (Elixir, transducers)

`foldUntil` already is Elixir's `reduce` without `:suspend`. C adds step transformers
and source functions (`stubs/option_c.mdk.txt`, checks once the alias declares its row,
`type Step (e : Effect) r a`):

```medaka-nocheck: signatures from stubs/option_c.mdk.txt, checked there
type Step (e : Effect) r a = r -> a -> <e> ControlFlow r
mapping     : (a -> <e> b) -> Step e r b -> Step e r a
filtering   : (a -> <e> Bool) -> Step e r a -> Step e r a
takingWhile : (a -> <e> Bool) -> Step e r a -> Step e r a
dropping    : Int -> Step e r a -> Step e r a        -- state in a Ref
indexing    : Step e r (Int, a) -> Step e r a        -- state in a Ref
iterateR    : (a -> a) -> a -> Step e r a -> r -> <e> r
rangeR      : Int -> Int -> Step e r Int -> r -> <e> r
foldChars   : Step e r Char -> r -> String -> <e> r
```

- No value type: without rank-2 types a pipeline is applied at one accumulator type and
  cannot be stored and run twice with different consumers.
- `zip`, `append` of two sources interleaved, `cycle` over a stored sequence: no
  signature. Adding `:suspend` hands back the rest of the walk as a closure, which is B1.
- String cursor: a fold over characters; the cursor's step is used inside, not exposed.
- Lockstep: not expressible; falls back to two lists.
- Effects and resources: the best of the three. The source owns its loop, so a source
  over a `file.Reader` finishes inside `withReader`, which is D1's law S6.

### D. B1 for values, D1's sources for effects

The ruled design (Val, 2026-12-01; section 10): B1 with a pure `Seq a`, and effectful
iteration left to the byte-stream layer, where D1 already has `Source e` and `Sink e`
and the scoped owners. `lines` over a source is a fold with early exit (C's shape, at
D1's types), not a `Seq`. It is the only option that makes lockstep walks and infinite
sources first-class (table 2) without a second interface, and it is spelled out in
section 9.

## 5. What each option gives the five programs

| Program | A | B1 / D | B1e | C |
|---|---|---|---|---|
| Lockstep of two maps | two lists | `map.toSeq`, no growing allocation | same as B1 | two lists |
| Early exit | `foldUntil` (today) | `foldUntil`, plus `takeWhile`/`dropWhile` on `Seq` | same, effectful predicates allowed | `takingWhile` |
| String cursor | cursor plus `S.unfold` by hand | `string.chars` | same | `foldChars` |
| Infinite source | `seq` | `seq`, and `find`/`any` through `Foldable` | `seq`, own consumers | source functions |
| Fused pipeline | hand fusion or `fold` | none (the optimizer's) | none | transducers, cheapest measured |
| Effectful source (D1 `lines`) | fold | fold over `Source e` (D) | `Seq <FileRead p \| e> String` | fold |

## 6. Laws a design under B1 or D should hold

- **I1. One internal interface.** `Foldable` (with `foldUntil`) is the only interface a
  generic function iterates through. A lazy type is an instance of it.
- **I2. One external type.** No module exports its own iterator type; a module exports
  adapters into `Seq`. The string cursor is a position, not an iterator, and stays.
- **I3. A `Seq` is persistent.** Traversing the same value twice gives the same
  elements. This is why the type is pure: OCaml's and Swift's regret is a lazy type that
  is sometimes single-use and says so only in documentation. (Under B1e the law becomes
  "persistent when its row is empty", which is the OCaml position.)
- **I4. `toSeq` only on persistent containers.** A lazy view of a container that is
  mutated in place (`Array` through `IndexMut`, `Vector`, `HashMap`, `HashSet`) sees
  later writes, which Rust forbids with the borrow checker and OCaml leaves unspecified
  for `Hashtbl.to_seq` (*memory*). Those containers get `toSeq` only with a caller and
  then copy first.
- **I5. Every loop is chunked until the interpreter has tail calls.** Each consumer and
  each adaptor that may skip an unbounded run of elements (`filter`, `dropWhile`,
  `drop`, `flatMap`) is written in chunks and carries a 100,000-element test row on
  every engine (roadmap §0, "Limits").
- **I6. No fusion machinery in the library.** No rewrite rules, no `Skip`
  constructor in the public step. Per-element cost is
  `MedakaLang/medaka#5451`'s (optimizer: static-argument specialisation).

## 7. Measurements

Pipeline: elements `1..n`, `map (* 3)`, keep the even ones, sum. Per-element figures
are `(I(10^6) - I(10^5)) / 900,000` so start-up and compilation cancel; bytes are the
same difference of `allocBytes ()` read around the pipeline. `run` cannot reach 10^5
for most variants, so its column is `(I(2·10^4) - I(10^4)) / 10^4`. Wasm is node's
`instructions:u` with the JIT included, the same difference over `10^5..10^6`: a coarse
signal only.

Commands (one script per table; each line of `out/results.tsv` is one run):

```text
sh measure_all.sh          # every probe at 10^4, 10^5, 10^6 on native, vm, run
sh measure_run20k.sh       # the 2·10^4 row for the run column
sh wasm_all.sh             # wasm, with MEDAKA_WASM_EMITTER from test/wasm/build_wasm_oracle.sh --modules-only
sh summarize.sh            # per-element table -> out/per_element.tsv
# inside run_one.sh, per probe and size:
MEDAKA_STRICT=1 medaka build probe.mdk -o probe.bin
perf stat -x, -e instructions:u probe.bin
perf stat -x, -e instructions:u env MEDAKA_STRICT=1 medaka run --engine vm probe.mdk
perf stat -x, -e instructions:u env MEDAKA_STRICT=1 medaka run probe.mdk
```

**Table 1. Pipeline cost per element.**

| Variant | File | native instr | native bytes | vm instr | run instr | run at 10^5 | wasm instr |
|---|---|---:|---:|---:|---:|---|---:|
| hand-fused loop | `t_v0_hand` | 4.0 | 0 | 1,060 | 30,736 | `E-STACK-OVERFLOW` | 320 |
| A: list per stage | `t_va_list` | 397 | 80 | 8,059 | 143,671 | `E-STACK-OVERFLOW` | 2,839 |
| A: one `fold`, fused by hand | `t_va_fold` | 163 | 32 | 4,522 | 49,068 | `E-STACK-OVERFLOW` | 1,149 |
| B3: step and state | `t_vb_step` | 428 | 120 | 18,604 | 62,760 | `E-STACK-OVERFLOW` | 1,148 |
| B2: Rust-shape interface | `t_vb_iface` | 612 | 200 | 32,851 | 96,533 | `E-STACK-OVERFLOW` | 943 |
| B1: `seq.mdk` as shipped | `t_vc_seq` | 1,136 | 409 | 14,264 | 190,587 | completes (and 10^6) | 2,258 |
| C: transducers over a range source | `t_vd_reduce` | 139 | 16 | 8,411 | 66,805 | `E-STACK-OVERFLOW` | 839 |
| C: transducers through `foldUntil` on a list | `t_vd_foldUntil` | 275 | 48 | 8,756 | 65,279 | `E-STACK-OVERFLOW` | 1,674 |

All variants print `750001500000` at 10^6 on native, vm and Wasm.

What it says:

- **No external encoding beats the list pipeline on native.** The cheapest external
  form (B3) is 8% more instructions and 50% more bytes than `t_va_list`; `seq.mdk` is
  2.9 times the instructions and 5.1 times the bytes. Each stage allocates an `Option`
  and a pair per element, and `seq.mdk` adds a thunk per element and its chunk
  bookkeeping. The claim in `MedakaLang/medaka#4513` (iteration protocol) that a lazy
  pipeline "allocates none" holds only once the optimizer removes those
  (`MedakaLang/medaka#5451` (optimizer: static-argument specialisation)).
- **Internal iteration is the fast path here too.** Transducers over a source loop
  (C) are the cheapest library form on native, vm and Wasm: 139 instructions and 16
  bytes, the `Continue` cell. That is Rust's own advice (`for_each`, `try_fold`) in
  Medaka terms, and it is what `foldUntil` already offers.
- **The VM ranks them differently.** On the VM `seq.mdk` (14,264) beats the B2 and B3
  forms, and lists are cheaper than all external forms. Engine rankings are not stable
  enough to choose an encoding on speed; the choice is on expressiveness.
- **Under `run`, only the chunked code survives.** Every unchunked loop stops at 25,000
  elements; `seq.mdk` completes 10^6 at about 190,000 instructions per element.

**Table 2. Lockstep comparison of two `Map Int Int`, per element** (minus the cost of
building the maps, `lockstep/l_build.mdk.txt`; `lockstep/`).

| Variant | equal maps, native instr | bytes | vm instr | vm bytes | first key differs, bytes at 10^6 |
|---|---:|---:|---:|---:|---:|
| shipped `Eq (Map k v)`: `eq (entries a) (entries b)` | 1,931 | 128 | 2,720 | 128 | 128,000,000 |
| tree enumeration in lockstep (OCaml's `Map.equal`) | 283 | 96 | 30,649 | 240 | 0 |
| the same enumeration as `Seq (k, v)` through `S.unfold` and `S.next` | 1,445 | 480 | 56,305 | 1,808 | 4,096 |

The VM columns were measured with the lockstep walk in a user module (`lockstep/l_enum.mdk.txt`), which the VM runs as bytecode, against the shipped `Eq` in `stdlib/`, which the VM runs as linked native code, so they are not a like-for-like VM cost. The in-library figures for `Eq (Map Int Int)` on equal maps, per element, are the shipped body against the lockstep walk in `stdlib/map.mdk` (`reports/S-lockstep-eq.md` §6.2, medians of rounds 1 to 3): native 431.7 to 286.4 instructions, and `run` 161,631 to 124,126 (single-shot and noisy under `run`, by up to 70 M instructions per GC cycle).

With the first key different, the two lazy forms allocate a constant amount at every
size (at most 8,176 bytes at 10^4, 10^5 and 10^6), and the entry-list form allocates
128 bytes per element. The entry-list form's instructions grow linearly in that case
(32 M over the build at 10^5, 333 M at 10^6); the lazy forms' differences do not
(enumeration +14.0 M and -1.9 M, `Seq` +11.8 M and +62.1 M), so they are not a
per-element cost. Where the `Seq` form's 62 M at 10^6 comes from was not traced
(collector work is the likely source; unverified). Part of the
entry-list form's cost in the equal case is the dictionary `Eq` on each tuple, not the
lists. Under `run` none of the lockstep probes reaches 10^5, because building the maps
through the prelude's `map` overflows first (`MedakaLang/medaka#5473` (`medaka run`
overflows on a long `map`)).

**Table 3. Facts the design leans on.**

| Question | Answer | Evidence |
|---|---|---|
| Does early exit stop the walk today? | Yes on every container: one predicate call | `out/facts/f_early_exit.*.txt` |
| What does a first-element hit cost? | 0 bytes on `List`, `Array`, `Vector`, `Heap`; 4,096 on `Map` (one GC block); 3,598,976 on a 10^5 `Deque` (no `foldUntil` override, the default builds `toList`) | same |
| Where is the interpreter's wall? | Between 24,000 (completes) and 25,000 (stops) iterations of a tail loop | `out/facts/wall.txt` |
| Does a closure-returning-closure sequence survive 10^5 under `run`? | Producing does (each `next` returns); consuming does only through the chunked `seq.fold`; a plain `next` loop does not | `t_vc_seq` vs `t_vb_step` rows |
| Does an effectful step type-check with the expected row? | Yes as `Seq (e : Effect) a`, with the two traps of section 2 | `facts/rows/*.check.txt` |
| Can an effect-indexed sequence be `Foldable`? | No (one spelling rejected soundly, the other inexpressible); a pure one can | `out/check_f_seq_foldable*.txt`, `out/facts/f_pureseq_foldable.*.txt` |
| Can an interface method hand out a sequence whose row the caller picks? | Yes, and an impl cannot hide an effect in it | `out/check_option_b_iface.txt`, `facts/f_iface_row_launder.mdk.txt` |

Not measured: allocation under the interpreter and Wasm per variant (`allocBytes` is
`<IO>`, and the Wasm probes drop it); the size and start-up cost of a `Foldable Seq`
instance in a program that imports `seq` (`MedakaLang/medaka#5404` (prelude instances in
every program) measured the prelude's instances; whether a non-prelude instance is
carried by non-importers was not checked); compile-time cost of the B2 instance chains.

## 8. Engines

- **`run` (tree-walker).** No tail calls, 25,000 frames. Under A nothing new is
  chunked. Under B1 and D, `seq`'s consumers and skipping adaptors are chunked, as
  `fold`, `find` and `filter` already are; `toList` of a `Seq` already reverses in
  32-element blocks. Under C, each source is the loop, so each source is chunked; the
  transducers themselves hold no loop. The cost of the chunked form under `run` is
  large (190,587 instructions per element for `seq.mdk` against 30,736 for a bare
  loop), and is paid only where the interpreter is used.
- **VM.** Completes every probe at 10^6. Its per-element costs rank the encodings
  differently from native (table 1), so no encoding is chosen on VM speed.
- **Native.** Completes everything. Lists and transducers are the cheap forms;
  external forms pay an `Option`, a pair and a call per stage per element.
- **Wasm.** Completes every pipeline at 10^6 (`out/wasm/results.tsv`). The lockstep
  and fact probes were not run on Wasm.
- **One rule on every engine.** None of the options needs an engine-specific path. The
  only divergence is the interpreter's wall, which law I5 covers and
  `MedakaLang/medaka#4811` (interpreter re-architecture) removes.

## 9. Surface under the ruled design (D)

Reviewed by Val on 2026-12-01 and approved. Built in sprint `stdlib-seq` (`MedakaLang/medaka#5551`). The `deque`, `heap` and `nonempty` adapters, which the review did not cover, are not built. The approved tables, with every
signature, edge case and example row, are on `MedakaLang/medaka#5535` (seq surface,
approved tables) and supersede the table below where they differ. Three names changed in
the review, each to match `list` or `core`: `append` is the `Semigroup` instance (`++`),
with a `Monoid` instance beside it; `scan` is `scanLeft`; the string adapter is
`string.toSeq`, not `chars`, because `string` already exports the strict `toChars`.
`chunks` yields `List a` groups, as `list.chunks` does. The `deque`, `heap` and `nonempty`
adapters and D1's `foldLines` were not part of that review.

The table as proposed:

| Module | Name | Signature | Note |
|---|---|---|---|
| `seq` | the thirteen B8 names | option A's signatures, section 4 | pure; bare names as OCaml's `Seq` and as `seq` does today, imported `as S` |
| `seq` | `impl Foldable Seq` | | `fold`, `foldUntil`, `foldRight`, `toList`; makes `sum`, `any`, `find`, `elem`, `length`, `maximum` work; `seq.fold` and `seq.find` stay as they are |
| `map` | `toSeq`, `toSeqFrom` | `Map k v -> Seq (k, v)`; `Ord k => k -> Map k v -> Seq (k, v)` | the enumeration measured in table 2 |
| `set` | `toSeq`, `toSeqFrom` | `Set a -> Seq a`; `Ord a => a -> Set a -> Seq a` | |
| `string` | `chars` | `String -> Seq Char` | over the existing cursor |
| `deque`, `heap`, `nonempty` | `toSeq` | `t a -> Seq a` | only with a caller (roadmap "held" rule) |
| D1 `stream` | `foldLines` (placeholder) | `(b -> String -> <e> ControlFlow b) -> b -> Source e -> <e> Result IoError b` | answers D1's open question as a fold |

Not proposed: an `IntoSeq` interface, a Rust-shape `Iterator`, transducers, `toSeq` on
`Array`, `Vector`, `HashMap`, `HashSet` (law I4), a `Skip` step.

Independent of the ruling, and needing no new surface: `Eq` and `Ord` on `Map` and
`Set` can walk the two trees in lockstep instead of comparing entry lists (table 2:
1,931 to 283 instructions per element on native when equal, 128 MB to nothing when the
first keys differ; the VM is slower with it, 2,720 to 30,649, which a chunked version
should be measured against before it lands); `Deque` can override `foldUntil`.

## 10. Rulings and adopted decisions

### Ruled by Val, 2026-12-01

Both questions were put to Val and ruled on 2026-12-01; the record is on
`MedakaLang/medaka#4513` (iteration protocol).

1. **Which protocol: D.** `Foldable` with `foldUntil` stays the only iteration
   interface. `seq.Seq a` is the one external, `next`-style iterator. Containers adapt
   into it with a free `toSeq` function per module, not an interface. `Seq` gets a
   `Foldable` instance. The string cursor's API does not change. There is no Rust-shape
   `Iterator` interface, no transducer vocabulary and no fusion machinery in the library.
   Declined: A (`Foldable` only; lockstep walks stay two entry lists, 128 MB to compare
   two 10^6 maps whose first keys differ, table 2) and C (reduce with control; no `zip`
   or lockstep, and no value type without rank-2 types). Accepted cost: a second
   iteration concept beside `Foldable`; `seq.mdk`'s encoding is the most expensive
   pipeline measured on native (1,136 instructions and 409 bytes per element, table 1)
   until `MedakaLang/medaka#5451` (optimizer: static-argument specialisation) lands;
   every consumer is chunked for the interpreter.
2. **Effect row: none.** `Seq a` is pure. Effectful iteration stays in the byte-streams
   design's `Source e` as folds with early exit, so the open question of
   [`BYTE-STREAMS-DESIGN.md`](BYTE-STREAMS-DESIGN.md) is answered: `lines` over a source
   is a fold, not a lazy sequence. Declined: B1e, `Seq (e : Effect) a`, which would carry
   D1's sources but cannot be `Foldable` today (section 2, fact 2), is persistent only
   for the empty row, and changes the signature of every `seq` name and of
   `grapheme.lazySplit`. Accepted cost: no lazy `zip` of two effectful sources (two files
   read line by line) without a hand-written loop, and an effectful generator (a counter
   in `<Rand>`) is not a `Seq`. An effect-indexed sequence type can be added beside the
   pure one later without changing a shipped signature.

### Adopted under decision triage

Each can be overturned in one line.

- **I-1. No Rust-shape `Iterator` interface with one type per adaptor.** Medaka has no
  associated or existential types, so the iterator's state type would leak into every
  signature, and the shape measured slowest of the external forms (612 instructions and
  200 bytes per element against 428 and 120 for the step form, table 1) because its
  justification in Rust, monomorphisation, does not exist here. Alternative: B2.
- **I-2. No fusion machinery in the library** (no rewrite rules, no stream-fusion `Skip`
  step, no transducer vocabulary added for speed). Per-element cost is removed by the
  optimizer: Val's ruling of 2026-11-28 on `MedakaLang/medaka#5451` (optimizer:
  static-argument specialisation) puts it there, and GHC's `foldr/build` shows fusion
  is fragile when it lives in library rules. Alternative: option C's transducers,
  measured cheapest today (139 instructions, 16 bytes per element).
- **I-3. The step shape is `next : Seq a -> Option (a, Seq a)`**, with no `Skip`
  constructor. Val's ruling on `MedakaLang/medaka#4490` (String cursor) fixed the
  iterator step as `state -> Option (item, state)` so the string cursor joins with no
  API change, and OCaml's `Seq` node has the same two cases. Alternative:
  `Yield | Skip | Done`, which keeps `filter` loop-free under the interpreter at the
  price of every `next` caller looping over `Skip`.
- **I-4. `toSeq` is a free function in each container module, not an interface**:
  `map.toSeq`, `set.toSeq`, `string.chars`, no `IntoSeq`. OCaml's containers each export
  `to_seq` and the shape is not regretted, and the roadmap's rule is that a name waits
  for a caller (no generic caller exists). The interface was probed and is expressible
  and sound (`stubs/option_b_iface.mdk.txt`, `facts/f_iface_row_launder.mdk.txt`), so
  adding it later is additive. Alternative: `interface IntoSeq t where toSeq : t a -> Seq a`,
  or a `Foldable` method.
- **I-5. Every `Seq` consumer and every adaptor that may skip an unbounded run is written
  in chunks, with a 100,000-element row on every engine.** The roadmap's section 0
  "Limits" rule requires it, and a tail loop was measured to stop between 24,000 and
  25,000 iterations (`out/facts/wall.txt`; only the chunked `seq.mdk` completes 10^6
  under `run`). Alternative: wait for the VM to replace the tree-walker before writing B8.
- **I-6. The string cursor does not change.** `StrCursor`, `startCursor`, `nextChar` and
  `sliceBetween` stay, and a character sequence is
  `string.chars s = S.unfold nextChar (startCursor s)`. Val's 2026-10-26 ruling separated
  position from iteration and made the cursor iterator-shaped for exactly this.
  Alternative: make the cursor itself the sequence type.
- **I-7. `toSeq` only on persistent containers.** `Array`, `Vector`, `HashMap` and
  `HashSet` get none until a caller exists, and then it copies. A lazy view of a
  container mutated in place observes later writes; Rust prevents that with the borrow
  checker, Java fails fast, and OCaml documents `Hashtbl.to_seq` as unspecified under
  mutation (*memory*, not re-read), and Medaka has none of these. Alternative: a lazy
  view with the hazard documented.
- **I-8. B8's names stay bare** (`zip`, `range`, `iterate`, `takeWhile`) although `list`
  and `array` export the same names. OCaml's `Seq` reuses `List`'s names, and the module
  header of `seq.mdk` already says to import it `as S`. Alternative: a `seq` prefix or
  suffix on each name.
- **I-9. `Seq` gets `impl Foldable Seq`**, which ruling 2 makes live. One internal
  interface, and `find` and `any` on an infinite `Seq` then terminate on all three
  engines (`out/facts/f_pureseq_foldable.*.txt`). Alternative: keep `seq`'s own `fold`
  and `find` as the only consumers.

### Not decisions

- **`Deque` has no `foldUntil` override** (3,598,976 bytes for a first-element hit at
  10^5): a performance gap of the kind `MedakaLang/medaka#4546` (foldUntil default
  allocates) fixed for five other containers, reversible and internal. Follow-up:
  `MedakaLang/medaka#5533` (Deque has no foldUntil override).
- **`Eq` and `Ord` on `Map` and `Set` by lockstep enumeration instead of entry lists.**
  Internal, no surface change, measured (table 2). A measurement decides it once a
  chunked version is measured on every engine. Follow-up: `MedakaLang/medaka#5534`
  (Map/Set Eq and Ord build both entry lists).
- **The surface of `lines` over a byte source.** Owned by D1: ruling 2 gives the shape
  (a fold with early exit over `Source e`), and the name and signature of `foldLines`
  are settled in D1's surface review.
- **The interpreter's recursion wall.** Owned by `MedakaLang/medaka#4811` (interpreter
  re-architecture; its D11, adopted). This note only applies the existing chunking rule
  (I-5).

## 11. Order of work

1. Surface review of section 9: done, 2026-12-01.
2. Independent of it: `Map`/`Set` `Eq` and `Ord` by lockstep enumeration, measured on
   all engines first (`MedakaLang/medaka#5534` (Map/Set Eq and Ord build both entry
   lists)): built. `Deque.foldUntil` (`MedakaLang/medaka#5533` (Deque has no foldUntil
   override)): not built.
3. `seq`: the `Foldable` instance, then B8 in chunks with a 100,000-row test per name on
   every engine (`MedakaLang/medaka#5535`): built.
4. `map.toSeq`, `map.toSeqFrom`, `set.toSeq`, `set.toSeqFrom`: built. The string adapter
   is built as `string.toSeq`, the name section 9 approved, where this step first wrote
   `string.chars`.
5. D1's `lines` as a fold when `stream` is built.
