# Task: classify GitHub issues of the Medaka compiler by what a formal model of its effect system would have caught

You are classifying issue reports. You do not fix, run or file anything. Do not run `env`, `printenv`,
`set` or `export -p`. Do not use the network. Read only the files named below.

## Background (read once)

Medaka is a functional language whose types carry **effects**: every function arrow has a row such as
`<FileRead "cfg/*", Stdout>` saying what the function may ask its runtime for. `FileRead "cfg/*"` is a
label with a **path bound** (an "authority"); `String @FileRead "cfg/*"` is a string typed as lying within
that bound; a row may end in a row variable (`<FileRead "cfg/*" | e>`). A program's row is compared with
a **policy** (`check-policy`, `run --policy`) and written out as a **manifest**. At run time the runtime
also checks each file, program and network request against a **grant**.

For months, holes in this system were found by adversarial hunting and patched one at a time. We are
weighing a different approach and want to know how many of the past issues it would have caught:

1. **KERNEL**: the typechecker writes out a fully explicit version of each program (every function's
   row, every instantiation of a row or authority variable, every literal's authority, impls as plain
   records of functions) and a second, small, independent checker re-checks that explicit program
   against simple rules. In that explicit language only an arrow carries a row, every type position has a
   kind, and nothing is inferred. If the typechecker wrongly accepts a program, the explicit program is
   ill-typed and the small checker rejects it loudly.
2. **PROOF**: the rules of that small language are proved sound on a machine (a program that checks only
   asks its runtime for what its row allows). A rule that is itself unsound, or missing, makes the proof
   fail when the rule is designed.
3. **MONITOR**: tests run programs with a monitor that records each request to the runtime and compares
   it with the checked row and with a reference model of the runtime's own grant check.
4. **ONEJUDGE**: tools that compare rows, policies and manifests call the one proved comparison function
   and have no second implementation of it.
5. **SPECDIFF**: the compiler is run against the reference checker on many programs; a program the
   reference accepts and the compiler refuses is reported (a precision fault, not a hole).

## What to do

Your list of issue numbers is the file given in your prompt. For each number `N`, read
`/var/tmp/medaka-scratch/claude-0/s/529572774706/scratchpad/classify/issues/N.md` (title, labels, the
first 3,800 characters of the body). Then append ONE line to your output file (named in your prompt)
**before reading the next issue**, so nothing depends on your memory. Use a shell `printf` with `>>`.
Do not skip a number: if the file is missing or empty, write the line with scope `MISSING`.

The line has seven fields separated by a TAB:

`N <TAB> scope <TAB> kind <TAB> layer <TAB> catch <TAB> confidence <TAB> reason`

### scope
- `IN`: a defect report about the effect system as described above: rows, labels, effect variables,
  authorities and path bounds, qualified types, effect-indexed data, the policy or manifest verdict, the
  runtime's enforcement of a grant (file, program, network; held directories; confinement), or a tool
  that reports an effect verdict (including `check --changed`, `medaka_explain`, `medaka test` where the
  subject is whether effect-bearing code was checked).
- `OUT`: anything else: other compiler defects (dispatch, shadowing, emitter, parser) with no effect
  content, sprints, epics, enhancements, tracking issues, known-red notes, stdlib surface requests.
  For `OUT` write `-` in the kind, layer and catch fields.
An issue that bundles several items ("hunt round N leftovers") is classified by its most severe
effect item; say which in the reason.

### kind (what went wrong)
- `ACCEPT`: an unsound accept. The checker or a tool accepted, or answered "ok", for a program that
  performs or permits an effect or authority beyond what is declared or granted, and that program can
  be run. Laundering belongs here.
- `ESCAPE`: at run time the program did, or learned, something outside the authority it was checked
  or granted (an enforcement hole in the runtime or the host).
- `REFUSE`: an honest program is refused, or an authority is derived wider than needed (fails safe).
- `DIAG`: the verdict is right or merely late; the message, place or printed form is wrong.
- `CRASH`: a crash, panic, hang, or engines disagreeing loudly on an effect construct.
- `DEBT`: refactor, cleanup, test coverage, documentation, design note.

### layer (where the fault lived)
- `L1` type form: a row or authority in a type-level position with no rule or a wrong rule: an alias,
  an impl head, a `requires` clause or context, a data index or kind slot, a qualifier under a
  constructor, an annotation, an extern declaration, the export or import of effect names.
- `L2` inference: inference order, generalization, instantiation, unification of rows or authorities,
  the authority solver, an obligation dropped or decided in the wrong scope, a literal's authority,
  defaulting.
- `L3` abstraction: deriving an authority from a string expression (append, interpolation,
  normalization, `..`, delimiters), the order or join of patterns, domain operations.
- `L4` construct coverage: a term-level construct whose body was not effect-checked or was checked
  under the wrong row: impl and default-method bodies, `prop`/`test`/doctest bodies, top-level
  initializers, `do` steps, record update, guards, deriving, async tasks, handlers.
- `L5` dispatch: the effect depends on which impl runs; interface method rows; dictionaries.
- `L6` tooling verdict: `check-policy`, `run --policy`, manifest extraction, `check --changed`, MCP,
  `medaka_explain`, `medaka test`: a second implementation of a judgment, or a tool that reports more
  than it checked.
- `L7` runtime enforcement: the runtime's own check of a request against a grant; engines (tree
  evaluator, VM, native, wasm host) that enforce differently.
- `L8` host: the operating system beneath a request: symbolic links and races, `/proc`, child
  processes, the kernel confinement profile, the environment.
- `L9` design: the rule as specified was unsound or undecided; the fix was a design ruling.

### catch (which part of the proposed approach would have caught it; pick one)
Decide in this order:
1. A static unsound accept of a program (`ACCEPT` at L1, L2, L4, L5, sometimes L3):
   - the right rule was known and the checker failed to apply it somewhere: `KERNEL`;
   - the rule itself was wrong, missing or undecided, so a perfect implementation of the design of
     the day would still accept: `PROOF`;
   - it rests on a false or forgeable statement about a primitive, an extern, the FFI or a trusted
     declaration (the model must assume those): `AXIOM`.
2. The runtime's enforcement (`ESCAPE`, or `ACCEPT` at L7): wrong in the runtime's own logic, or
   engines differ: `MONITOR`. Wrong because of the operating system beneath (L8): `NONE`.
3. A tool's verdict (L6): where the tool had its own copy of the row, authority or policy
   comparison and the copy was wrong: `ONEJUDGE`. Where it answered for files or code it never
   read or ran: `NONE`.
4. A false refusal or imprecision in the static check (`REFUSE`): `SPECDIFF`.
5. `DIAG`, `CRASH`, `DEBT`: `NONE`, unless the crash or message is how an unsound accept showed
   (then classify it as the accept).
If two apply, choose the one that would have caught it earliest, and name the other in the reason.

### confidence
`H`, `M` or `L`: how sure you are of the catch field.

### reason
At most 25 words, plain, no TAB characters. Say what the hole was and why that catch.

## Worked examples

```
1094	IN	ACCEPT	L1	KERNEL	H	Effect-kinded argument slot not checked at unification; explicit term with a mismatched index is ill-typed.
803	IN	ACCEPT	L5	KERNEL	H	Impl body performed an effect under an effect-variable method; explicit dictionary field would not have the method's type.
2163	IN	ACCEPT	L1	AXIOM	M	User redeclared a catalog extern with a narrower row; primitive rows are assumptions the model must take from one trusted place.
6183	IN	ESCAPE	L7	MONITOR	M	Runtime's pattern check through a repointed link answered from the wrong place; a model of the grant check with links would differ.
6213	IN	ACCEPT	L6	NONE	H	check --changed answered "no errors" for files it never read; no type rule involved.
6216	IN	DIAG	L1	NONE	M	Ill-kinded alias reported late and at the importer; nothing unsound runs.
6041	IN	REFUSE	L2	SPECDIFF	H	Parameter first used as plain text then refused at a bound; inference order, fails safe.
5811	IN	DIAG	L6	NONE	H	Manifest printed axis names in a case the policy reader refuses; printing only.
4417	OUT	-	-	-	H	Enhancement request for a git library.
```

## When you finish

Check that your output file has exactly one line per number in your list (`wc -l`), fix any gap, and
reply with: the count of lines, the counts per catch value, and up to five issues you found hardest to
place (number and one sentence each). Do not paste the table.
