# Advanced Topics

[The Medaka Guide](../guide/00-introduction.md) gets you writing programs. The
chapters here go deeper into one part of the language at a time, for readers who
have finished the guide and want to know how a feature actually works, what it can
express, and where its edges are.

Some topics are a short sequence of chapters that starts from what the guide
already taught and builds up from there. Read those in order the first time; the
later chapters assume the earlier ones. The rest are single chapters that stand
on their own.

Every example that can run does run. As in the guide, a ` ```medaka ` block is
compiled by the test suite before a change can merge, and a block with output shown
beneath it is executed and the output compared. Where a chapter shows what
`medaka check` prints for a program, or quotes an error message, that text was
pasted from the compiler, not paraphrased.

## Topics

**Interfaces.** How the compiler chooses an implementation, the interfaces that
describe a type constructor or relate several types, and how to make a type of
your own work in a `do` block.

1. [How an Implementation Is Chosen](interfaces-1-selection.md). Selection by
   argument and by result, ambiguity, most-specific-wins, how a signature moves
   the choice, and where an `impl` may live.
2. [Type Constructors and Several Parameters](interfaces-2-shapes.md). Kinds,
   `Mappable` and `Foldable` for your own types, `Index` and `FromEntries`,
   defaults, and interfaces that require others.
3. [A Thenable of Your Own](interfaces-3-thenable.md). What `do` asks for, a
   worked implementation, the three laws, and the deferred family for types that
   hold a function.

**Concurrency.** Tasks that take turns on one thread, and the two things they
most often wait on.

1. [Tasks](concurrency-1-tasks.md). What a task is, starting and joining tasks,
   when tasks change over, waiting with a time limit, and the row of a task.
2. [Sockets](concurrency-2-sockets.md). A TCP server with a task per connection,
   time limits, and shutting down.
3. [Child Processes](concurrency-3-processes.md). Starting a program, talking to
   it through pipes, deadlines and cancellation, and stopping it.

**Writing and running programs.** One chapter each, in no particular order.

- [Layout](layout.md). The indentation rule: what opens a block, what continues
  a line, and how to read the errors.
- [Testing in Depth](testing.md). Failures, generators and shrinking, seeds, and
  test files that see a module's private names.
- [Engines and Targets](engines-and-targets.md). How `run`, `build` and
  WebAssembly differ, which primitives each provides, and checking a program
  against a target.
- [Projects with Dependencies](projects-with-dependencies.md). A library, an
  application that depends on it, what the boundary between them enforces, and
  dependencies pinned to a git commit.

**Working with the machine.**

- [Bytes and Binary Formats](bytes-and-binary-formats.md). Sized integers,
  `Bytes`, and encoding and decoding a binary layout.
- [Calling C](foreign-functions.md). Declaring and linking a foreign function,
  what can cross the boundary, and what the `FFI` label does not promise.

**Playground graphics.** [Canvas Animation](playground-animation.md) introduces
pure pictures, time and pointer input, retained simulation models, and the
playground's Run, Pause, Resume, and Stop controls.

**Effects.** How the effect row in a signature is inferred and checked, how effects
flow through higher-order functions, how to declare labels of your own, how a label
can carry a parameter that says *which* file, host, or variable a function may
touch, how that authority moves through data, and how the whole thing turns into a
capability manifest a host can read.

1. [What the Row Says](effects-1-rows.md). Latent and immediate effects, inference,
   the escape check, the built-in labels, and the rows of values.
2. [Effect Polymorphism](effects-2-polymorphism.md). Effect variables, open rows,
   callbacks, composition, interfaces, and callbacks stored in data.
3. [Labels, Manifests, and the Host](effects-3-labels.md). Declaring labels,
   `medaka manifest` and `check-policy`, `main` as the grant root, and FFI.
4. [Parameters and Authority](effects-4-authority.md). Prefix, Set, and Product
   domains, named arguments, how the compiler reads a path, and qualified values.
5. [Authority in Data](effects-5-data.md). Authority-indexed types, constructors as
   proof, invariance, existentials, and what may be exported.
6. [Effect-Indexed Types](effects-6-indexed.md). Types that store a computation and
   record its row in an index.
7. [Reference and Open Edges](effects-7-reference.md). Every spelling on one page,
   the diagnostics, and the known gaps.
8. [What the Check Guarantees](effects-8-threat-model.md). What is checked before
   a program runs and while it runs, what that rests on, and where it stops.
9. [The Kernel Backstop on Linux](effects-9-kernel-backstop.md). What the kernel
   holds a started program to under `run --policy` and in a built binary. A
   second line, outside what the check guarantees.
