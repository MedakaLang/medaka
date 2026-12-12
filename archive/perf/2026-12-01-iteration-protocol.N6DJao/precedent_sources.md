Primary sources read for the precedent survey on 2026-12-01 (through a fetch agent; quotes verbatim):

- OCaml Seq, https://ocaml.org/manual/5.2/api/Seq.html
  - `type 'a t = unit -> 'a node`, `Nil | Cons of 'a * 'a t`; "Since 4.07".
  - Since 4.14: is_empty, uncons, length, iteri, fold_lefti, for_all, exists, find, find_map, iter2,
    fold_left2, for_all2, exists2, equal, compare, init, repeat, forever, cycle, iterate, mapi, scan,
    take, drop, take_while, drop_while, group, memoize, once, Forced_twice, transpose, zip, map2,
    interleave, sorted_merge, product, map_product, unzip, split, partition_map, partition,
    of_dispenser, to_dispenser, ints.  cons/unfold/append 4.11; concat/flat_map 4.13; find_index 5.1.
  - "persistent, which means that the sequence can be used as many times as desired" /
    "ephemeral, which means that the sequence is not persistent."
  - Forced_twice: "raised when a sequence returned by Seq.once (or a suffix of it) is queried more than once."
  - NOT VERIFIED: the Stream deprecation (4.14) and removal (5.0) dates; the 5.2 API index has no Stream module.
- Rust, https://doc.rust-lang.org/std/iter/trait.Iterator.html
  - for_each: "In some cases `for_each` may also be faster than a loop, because it will use internal
    iteration on adapters like `Chain`."
  - try_fold: implementors should "try to implement this explicitly if it can do something better than
    the default `for` loop implementation" (read through an extracted summary).
  - https://doc.rust-lang.org/std/ops/trait.Try.html: "nightly-only experimental API (try_trait_v2 #84277)".
  - https://doc.rust-lang.org/std/async_iter/trait.AsyncIterator.html: "nightly-only experimental API (async_iterator #79024)".
- Elixir, https://hexdocs.pm/elixir/Enumerable.html (v1.20.5)
  - accumulator tags `:cont`, `:halt`, `:suspend`; result `{:done, _} | {:halted, _} | {:suspended, _, continuation()}`.
  - "This protocol also allows suspension of the enumeration, which is useful when interleaving between
    many enumerables"; "Enum.zip/2 uses suspension".
- Gleam, https://github.com/gleam-lang/stdlib/blob/main/CHANGELOG.md
  - v0.44.0 (2024-11-25): "The `gleam/iterator` module has been deprecated in favour of the `gleam_yielder` package."
  - v0.50.0 (2024-12-22): "The deprecated `iterator`, `regex`, and `queue` modules have been removed."
  - gleam_yielder docs: removed from the standard library "due not being commonly useful".
- Scala, https://www.scala-lang.org/api/2.13.x/scala/collection/immutable/Stream.html
  - "Deprecated (Since version 2.13.0) Use LazyList (which is fully lazy) instead of Stream (which has a lazy tail only)."
- Haskell vector-stream, https://hackage.haskell.org/package/vector-stream/docs/Data-Stream-Monadic.html
  - `Yield :: a -> s -> Step s a`, `Skip :: s -> Step s a`, `Done :: Step s a`.
  - NOT VERIFIED from a source: that `Skip` exists to keep `filter` non-recursive (the stream-fusion
    paper's argument, from memory).

Everything else in the survey (Swift, Clojure, Python, Koka, conduit/pipes/streaming, foldr/build) is
from memory and is marked as such in the note.
