# DIAGNOSTIC-CODES-DESIGN.md

**Status:** IMPLEMENTED — Stage 1 `ab61283c`, Stage 2 `761516e6`. Both stages landed:
codes are authored at push sites (`pushIncompleteImpl` → `"T-INCOMPLETE-IMPL"` in
`compiler/types/tc_global.mdk`, `"W-GUARD-INEXHAUSTIVE"` in
`compiler/driver/diagnostics.mdk`), and `cjDiagnostic` (`compiler/driver/diag_json.mdk`)
emits the full `code`/`kind`/`help`/`fix`/`range`/`severity` JSON contract. This doc's own
body never added a closing status line — it still reads as an open plan; treat the "Decided
upstream" box and the contract shape as the current source of truth, not "not yet decided."

Design + census for **stable error codes on every Medaka diagnostic**. Companion
to `ERROR-QUALITY.md` (the grading key / copy standard). This doc is the
implementation design for its §5 machine-readable contract and its "Open
decisions" §1 (code scheme) and §5 (warning-range regression).

**Decided upstream (do not re-litigate):**
- **Push-site threading** — codes are *authored* at each diagnostic-producing
  site (or at a per-stage chokepoint), never inferred by a post-hoc classifier.
- **Scheme: per-stage-prefixed readable kebab codes** — `L-*` lex, `P-*` parse,
  `R-*` resolve, `T-*` type, `W-*` warnings. Exact prefixes + per-kind codes
  proposed in §2.
- **Staging** — Stage 1 = codes + `kind` + the warning `{0,0}`-range fix; Stage 2
  = `help`/`fix` JSON fields. Both designed here; Stage 1 detailed.
- **Plain output ends the message with the code in brackets**:
  `error: f.mdk:1:7: unbound variable `x` [R-UNBOUND]`. The code comes last, so the
  `error: path:line:col:` prefix that editors and scripts parse is the same for every
  diagnostic. Errors and warnings of every stage carry it; a message of several lines
  carries it at the end of the first, and a `medaka.toml` message, whose lines are a fault
  each, at the end of every one. A lint finding keeps its leading `[rule-…]` and gets
  nothing more, and a runtime error keeps its `[E-…]` banner. Writers: `headText` and
  `withCode` (`compiler/driver/diagnostic_value.mdk`). The JSON `message` has no code in it.
  §5's census and its "JSON-only" recommendation predate this.
- **`range` for an UNLOCATED diagnostic is `null`, never `{0,0}`** (#789). A `Diag`
  with `loc = None` (a genuinely span-less diagnostic — `R-MODULE-LOAD` and every
  other resolve/build-phase error with no node span) renders its `range` as JSON
  `null`. The key is **present with a null value, not omitted**, so a consumer can
  distinguish "diagnostic is unlocated" from "field is missing / older schema".
  `{0,0}` is a real position on source line 1 that a reader or editor would trust,
  so it must never stand in for "no location" — this mirrors the human path's
  `<unknown location>`. A diagnostic that genuinely sits at 0,0 carries a
  `Some (Loc … 0 0 …)` and still renders a real `{0,0}` range; only `None` becomes
  `null`. Renderer: `cjRangeOfLocIn`'s `None` arm (`compiler/driver/diag_json.mdk`).
  The `{0,0}` was OCaml-oracle byte-compat; the oracle was removed 2026-06-26, so
  the rationale is retired.

---

## 0. TL;DR for the orchestrator

- **Distinct error kinds per stage:** DERIVE, never read from here. Every code is one row of
  the registry table (section 0b); count the live codes of one prefix family from it:

  ```sh
  sed -n '/registry:begin/,/registry:end/p' compiler/DIAGNOSTIC-CODES-DESIGN.md | grep -c '^| `L-[A-Z0-9-]*` | live |'
  ```

  Replace `L-` with `P-`, `R-`, `T-`, `W-` or `E-` for the other families. The same count
  from the module is `grep -c '^codeText L' compiler/support/diag_codes.mdk`, and
  `diag_codes_doc_test.mdk` pins the two together. A written-down count has no derivation
  and no expiry, so none is kept here. Run the command.
- **Threading:** three push funcs in typecheck (`pushTypeError`,
  `pushTypeErrorOnce`, `pushTypeErrorOnceAt`) are the only type-error entry
  points → **~55 call sites** must supply a code. Resolve needs **0 call-site
  changes** (one new `resErrorCode : ResError -> Code`, 13 arms). Lex/parse
  attach at their ADT boundary (few sites). **`kind` is DERIVED from the code
  prefix** — only `code` is authored.
- **Golden churn (measured on prototype):**
  - **JSON-only** (code/kind in `cjDiagnostic`): **9** `check_json` goldens (+ a
    handful of LSP JSON goldens). `error_quality` / `native_cli` **unchanged**.
  - **CLI-shows-code** (code in the `ppDiagCliSrc` header): **35** `error_quality`
    goldens + **~57** `native_cli/check` goldens + the 9 JSON = **~100** goldens.
    (`diff_compiler_diagnostics` stays clean iff we keep the code out of `ppDiag`,
    the loc-free diff form — a deliberate lever.)
  - **Recommendation: Stage 1 = JSON-only** (≈9 goldens; satisfies ERROR-QUALITY
    §5 "add `code`+`kind` to every diagnostic"). CLI `[CODE]` is a separate
    opt-in with a one-time ~90-golden recapture.
- **Warning-range locus:** `cjDiagnostic`'s `SevWarning (Some loc)` arm
  (`diagnostics.mdk:528-537`) bakes `path:L:C: Warning:` into `message` and emits
  `{0,0}`. The loc is already snapshotted (`matchWarningLocs`, M2 confirmed); the
  fix is renderer-side + threading loc through the multi-module warn path.
- **Stage-1 size: M.** No re-mint (diagnostics/typecheck self-compile but are not
  the emitter); cost is the ~55 authored codes + fixpoint + golden recapture.

---

## 0b. The registry

The canonical list of every code the compiler and the C runtime mint, one row per code. `live`
codes are exactly the `allDiagCodes` of `compiler/support/diag_codes.mdk`; `retired` and `reserved`
texts are never reused and have no constructor; `runtime` codes are minted only by the C runtime
(`runtime/medaka_rt.c`), and `host` codes only by the playground's scripts.
`compiler/support/diag_codes_doc_test.mdk` pins this table against the module both ways, every
`runtime error [E-...]` banner in the C runtime against the table, and every code named in the
text of a compiler module or a `playground/*.{js,mjs}` script, outside its line comments, against
the `live`, `runtime` and `host` rows. A code named only in a line comment is not checked.
The tables below stay as narrative.

[`docs/reference/errors.md`](../docs/reference/errors.md) explains the codes to people who
write Medaka programs. A new `live` or `runtime` row needs an entry there, or a place in the
`unexplained` list of `test/error_page_test.mdk` if it reports a defect of the compiler
itself; that test fails until it has one.

<!-- registry:begin -->
| Code | Status | Meaning |
|---|---|---|
| `B-FFI-LIB-NOT-FOUND` | live | `medaka build`: a foreign library the build's packages declare is not found by the linker; names the library, the manifest line that decided it, where it was searched and the root line to write (`compiler/driver/link_inputs.mdk`, `missingLibMsg`) |
| `E-AMBIGUOUS-DISPATCH` | live | dispatch on a receiver type with more than one impl at that head is undecidable |
| `E-CYCLIC-VALUE` | retired | a value read itself while being forced; every engine initialises values strictly and `check` rejects the cycle with `T-CYCLIC-VALUE` |
| `E-DIV-ZERO` | live | integer division by zero |
| `E-GRAPHICS-INITIALIZATION` | host | the playground's animation host failed before a program's first frame (`playground/animation_host.mjs`) |
| `E-GRAPHICS-PROTOCOL` | host | a message or call between the playground's page, worker and program breaks the animation protocol (`playground/animation_protocol.mjs`) |
| `E-INDEX-OOB` | live | list/array/string index out of bounds |
| `E-INT-OVERFLOW` | live | `Int` `+`, `-`, `*`, negation or `/` whose result is outside `intMinBound .. intMaxBound` |
| `E-LET-REFUTE` | live | refutable `let` pattern failed |
| `E-MAIN-ASYNC-PAYLOAD` | live | the entry main has an unsupported async payload (playground) |
| `E-MOD-ZERO` | live | integer modulo by zero |
| `E-NO-MAIN` | live | no main in the file |
| `E-NONEXHAUSTIVE-MATCH` | live | `match` had no arm for the runtime value |
| `E-NOT-A-FUNCTION` | live | a call whose head evaluates to a value that is not a function |
| `E-PANIC` | live | explicit user `panic` |
| `E-PHYS-DUPLICATE` | live | one function, type or global is declared or defined twice |
| `E-PHYS-SHAPE` | live | a direct call supplies a different operand count from the definition's parameter count |
| `E-PHYS-UNDECLARED-FUNCREF` | live | a `ref.func` in a body names a function no `(elem declare func …)` lists |
| `E-PHYS-UNDECLARED-TYPE` | live | a function is declared `(type $T)` and the type section declares no `$T` (#4528) |
| `E-PHYS-UNCHECKED` | live | materialized physical text has a missing, changed or malformed call receipt |
| `E-PHYS-UNDEFINED` | live | a call, `ref.func` or global access names an identity nothing in the module defines |
| `E-SLICE-OOB` | live | slice bounds out of range |
| `E-STACK-OVERFLOW` | live | evaluation recursion past the depth guard |
| `E-VARIANT-UPDATE` | live | a named-field update `Con {..}` of a value built by a different constructor of the type (the `DiagCode` constructor is `EVariantUpdateMiss`, since `EVariantUpdate` is the AST expression) |
| `E-VM-FAILURE` | live | VM compilation, loading, or execution could not complete |
| `E-WASM-NO-BINDING` | live | a wasm extern has no host binding on this target |
| `L-BAD-BYTE-LITERAL` | live | A byte literal `b'x'` that is empty, has more than one character, or has a bad escape (`\x` needs exactly two hex digits, 00-FF) |
| `L-BAD-CHAR` | live | unexpected character |
| `L-BAD-CHAR-LITERAL` | live | A character literal that is not exactly one codepoint (#668) |
| `L-BAD-ESCAPE` | live | invalid escape sequence |
| `L-BAD-UNICODE-ESCAPE` | live | Any `\u{…}` escape the lexer must reject |
| `L-BARE-UNICODE-ESCAPE` | live | A `\u` immediately followed by a hex digit rather than `{` |
| `L-BLOCKCOMMENT` | live | `/* … */` C-style block comment (suggest `{- … -}` block / `--` line) |
| `L-BYTE-LITERAL-IDENT` | live | An identifier spelled like a byte literal (`b'a'`); suggest a rename (`b_a`); help text only, no machine fix |
| `L-BYTE-NON-ASCII` | live | A byte literal whose character is not ASCII (`b'é'`); the fix-it lists its UTF-8 bytes as `b'\xNN'` literals |
| `L-FLOAT-OVERFLOW` | live | float literal whose magnitude overflows the IEEE-754 double range |
| `L-HS-DOLLAR` | live | stray `$` |
| `L-HS-LAMBDA` | live | stray `\` |
| `L-INT-OVERFLOW` | live | an integer literal that does not fit its type |
| `L-MALFORMED-FLOAT` | live | A `.` next to digits with no valid float on the other side |
| `L-GLUED-NUMBER` | live | a letter directly after a number (`1a`, `0xZZ`, `10u8`) |
| `L-MALFORMED-RADIX` | live | `0x`/`0b`/`0o` immediately followed by the digit separator `_` (`0x_FF`) |
| `L-NESTED-INTERPOLATION` | retired | a string inside an interpolation hole opened a hole of its own; such a string is read as an interpolation like any other |
| `L-QUOTE-AFTER-BLOCK` | live | a `"` directly after the closing `"""` of a block, plain or raw |
| `L-RAW-ENDS-EARLY` | live | a `r#"…"#` literal that ended at a `"#` inside the text it was written to hold |
| `L-SEMICOLON` | live | trailing `;` statement terminator (suggest newline/indentation separation) |
| `L-UNTERMINATED-COMMENT` | live | unterminated block comment |
| `L-UNTERMINATED-STRING` | live | unterminated string literal |
| `P-BAD-NEQ` | live | `!=` used for not-equal (suggest `/=`) |
| `P-BRACE-BLOCK` | live | C-style `{ … }` brace block on `if` (suggest `then`/`else` + indentation) |
| `P-DEF-KEYWORD` | live | foreign `def`/`function` header (suggest `f x = …`) |
| `P-DO-ENDS-IN-BINDING` | live | a `do` (or `defer`) block whose LAST statement is a `let` or an `x <- e` bind |
| `P-FOR-WHILE` | live | foreign `for`/`while` loop (suggest recursion or list functions) |
| `P-GUARD-BAR-IN-MATCH` | live | `/` used for a MATCH-ARM guard, which uses `if` |
| `P-GUARD-IF-IN-EQUATION` | live | `if` used for an EQUATION (function-clause) guard, which uses `/` |
| `P-HS-CASE` | live | Haskell `case … of` (suggest `match e` with `pattern => body` arms) |
| `P-HS-OPERATOR` | live | a Haskell operator Medaka spells another way: `!!`, `>>=`, `<$>`, `^` |
| `P-HS-SIG` | live | Haskell `f :: T` type-signature syntax |
| `P-MISSING-WHERE` | live | an `interface`/`impl` header with members indented below it but no `where` |
| `P-NO-POW-OPERATOR` | live | `**` exponentiation |
| `P-OCAML-MATCH-WITH` | live | OCaml `match e with` |
| `P-PARSE` | live | general "expected …" parse failure (umbrella) |
| `P-RAW-STRING-AFTER-DOT` | live | a `.` glued to a raw string literal (`p.r"x"`; suggest a space after the `r`) |
| `P-RESERVED-KEYWORD` | live | a reserved keyword (`as`, `test`, `type`, …) used where a variable/pattern name is expected |
| `P-UNEXPECTED-EOF` | live | unexpected end of input |
| `P-WHERE-BODY-SAME-LINE` | live | an `interface`/`impl` member written on the same line as `where` |
| `R-ABSTRACT-CTOR-IMPORT` | live | resolve error `AbstractCtorImport` |
| `R-ABSTRACT-FIELD` | retired | a record-head field on a type exported abstractly; a record head is a constructor occurrence judged against the constructor it binds, so a field that constructor lacks is `R-UNKNOWN-FIELD` (`R-FIELD-NOT-IN-RECORD` when another record owns the field) |
| `R-AMBIGUOUS-CTOR` | live | resolve error `AmbiguousConstructor` |
| `R-AMBIGUOUS-EFFECT` | live | resolve error `AmbiguousEffect` |
| `R-AMBIGUOUS-INTERFACE` | live | resolve error `AmbiguousInterface` |
| `R-AMBIGUOUS-OCCURRENCE` | live | resolve error `AmbiguousOccurrence` |
| `R-AMBIGUOUS-TYPE` | live | resolve error `AmbiguousType` |
| `R-AS-PATTERN-MISPLACED` | live | resolve error `AsPatternMisplaced` |
| `R-BARE-CTOR-IMPORT` | live | resolve error `BareCtorImport` |
| `R-BUILD-FAILED` | live | `medaka build --json` failed at the emit or link stage, after the front-end check came back clean |
| `R-CANNOT-DERIVE` | live | a `deriving (…)` name no deriver claims (#421) |
| `R-CLAUSE-ARITY` | live | resolve error `ClauseArityMismatch`: the clauses of one function take different numbers of parameters |
| `R-DEFAULT-WITHOUT-SIGNATURE` | live | resolve error `DefaultWithoutSignature` |
| `R-DUP-BINDER` | live | resolve error `DuplicateBinder` |
| `R-DUP-BINDING` | live | resolve error `DuplicateValueBinding` |
| `R-DUPLICATE-BINDING` | live | resolve error `DuplicateBinding` |
| `R-DUPLICATE-DEF` | live | resolve error `DuplicateDefinition` |
| `R-DUPLICATE-IFACE-METHOD` | live | resolve error `DuplicateInterfaceMethod` |
| `R-DUPLICATE-METHOD-VALUE` | live | resolve error `DuplicateMethodValue`: an interface method and a top-level binding of one name in one module |
| `R-DUPLICATE-REEXPORT` | live | resolve error `DuplicateReexport`: two `export import` members carry two declarations under one name |
| `R-DUPLICATE-SIGNATURE` | live | resolve error `DuplicateSignature` |
| `R-EFFECT-LABEL-NO-MEMBERS` | live | an effect label imported with (..) has no constructors to bring |
| `R-EXTERN-WITH-BODY` | live | resolve error `ExternWithBody` |
| `R-FIELD-NOT-IN-RECORD` | live | resolve error `FieldNotInRecord` |
| `R-FILE-NOT-FOUND` | live | the CLI target path could not be read, or names a built program |
| `R-FILE-NOT-UTF8` | live | the CLI target file is readable but its bytes are not valid UTF-8 |
| `R-IMMUTABLE-ASSIGN` | live | resolve error `ReassignImmutable` |
| `R-IMPORT-OWN-NAME` | live | resolve error `ImportOwnName`: an explicit import of a name the module declares at top level |
| `R-INTERNAL-EXTERN` | live | resolve error `InternalExternAccess` |
| `R-METHOD-NOT-IN-INTERFACE` | live | resolve error `MethodNotInInterface` |
| `R-MISPLACED-AUTHORITY-BINDER` | live | resolve error `MisplacedAuthorityBinder` |
| `R-MISPLACED-CONTEXT` | live | resolve error `MisplacedContext` |
| `R-MODULE-LOAD` | live | the multi-module load step failed (missing or cyclic import, unreadable module) |
| `R-NEWTYPE-CTOR-PRIVATE` | live | resolve error `NewtypeCtorNotExported` |
| `R-NO-EXPORTED-CTORS` | live | resolve error `NoExportedConstructors` |
| `R-NONREC-VALUE-LET` | live | resolve error `NonRecursiveValueLet` |
| `R-OR-PATTERN-BINDERS` | live | resolve error `OrPatternBinders`: the alternatives of an or-pattern do not bind the same names |
| `R-OR-PATTERN-MISPLACED` | live | resolve error `OrPatternMisplaced`: `(a \| b)` outside a binding LHS |
| `R-ORPHAN-SIGNATURE` | live | resolve error `OrphanSignature` |
| `R-PACKAGE-MANIFEST` | live | a `[dependencies]` line of a `medaka.toml` the load reads is invalid (two directories for one name, a name that shadows a module, a directory that does not exist, a key that is not the name of the package it names, a directory that holds no package: no manifest, no name, or the stdlib) |
| `R-PRIVATE-NAME` | live | resolve error `PrivateNameAccess` |
| `R-PRIVILEGED-REEXPORT` | live | resolve error `PrivilegedReexport` |
| `R-TEST-MODULE-IMPORT` | live | a file that is not `*_test.mdk` imports a `*_test.mdk` module |
| `R-UNBOUND` | live | resolve error `UnboundVariable` |
| `R-UNBOUND-AUTHORITY` | live | resolve error `UnboundAuthority` |
| `R-UNBOUND-TYPE-VAR` | live | resolve errors `UnboundSuperVariable`, `UnboundHeadVariable`, `UnboundRequireVariable` |
| `R-UNKNOWN-CTOR` | live | resolve error `UnknownConstructor` |
| `R-UNKNOWN-EFFECT` | live | resolve error `UnknownEffect` |
| `R-UNKNOWN-FIELD` | live | resolve error `UnknownField` |
| `R-UNKNOWN-INTERFACE` | live | resolve error `UnknownInterface` |
| `R-UNKNOWN-MODULE` | live | resolve error `UnknownModule` |
| `R-UNKNOWN-TYPE` | live | resolve error `UnknownType` |
| `T-ABSTRACT-FIELD` | live | abstract field |
| `T-ALIAS-ARITY` | live | a type alias written with the wrong number of arguments; reported at each place that writes it |
| `T-AMBIGUOUS-FIELD` | live | ambiguous field |
| `T-AMBIGUOUS-INSTANCE` | live | ambiguous instance |
| `T-AMBIGUOUS-METHOD` | live | ambiguous method (admitted set) |
| `T-AMBIGUOUS-REEXPORT` | live | ambiguous re-exported value |
| `T-AUTHORITY` | live | authority not admitted |
| `T-AUTHORITY-BINDER` | live | authority binder type |
| `T-AUTHORITY-DOMAIN` | live | authority binder domain |
| `T-AUTHORITY-ESCAPE` | live | existential escapes its scope |
| `T-AUTHORITY-EXISTENTIAL-SCOPE` | live | existential opened outside a scope, or updated in part |
| `T-AUTHORITY-INDEX-MISMATCH` | live | authority index mismatch |
| `T-AUTHORITY-KIND` | live | authority kind |
| `T-AUTHORITY-PATTERN` | live | pattern slot filled by a non-pattern |
| `T-AUTHORITY-PHANTOM-EXPORT` | live | phantom authority index exported |
| `T-BANG-ON-BOOL` | live | `!` on a `Bool` |
| `T-BIND-OUTSIDE-DO` | live | `<-` bind outside do |
| `T-CONFLICTING-IMPL` | live | conflicting impl |
| `T-CYCLIC-SUPERINTERFACE` | live | cyclic superinterface |
| `T-CYCLIC-VALUE` | live | a non-`main` top-level value whose initialiser evaluates a member of its own recursive group, or stores a value member as a direct component |
| `T-DISCARDED-VALUE` | live | discarded statement value |
| `T-DO-NOT-MONAD` | live | do not a monad |
| `T-EFFECT-ARG-UNCOVERED` | live | effect arg-occurrence uncovered |
| `T-EFFECT-INDEX-EAGER` | live | effect index eager |
| `T-EFFECT-INDEX-MISMATCH` | live | effect index mismatch |
| `T-EFFECT-KIND-MISMATCH` | live | an effect row and an ordinary type written in each other's slot, or one variable written as both in one type |
| `T-EFFECT-LAUNDER` | live | effect launder (impl body) |
| `T-EFFECT-LEAK` | live | effect leak |
| `T-EFFECT-PARAM` | live | effect param |
| `T-EFFECT-PARAM-VARIANCE` | live | effect param variance mismatch |
| `T-EFFECT-UNDETERMINED` | live | under-determined effect var |
| `T-EXPORT-OPEN-TYPE` | live | exported type or effect row nothing determines |
| `T-EXPORT-UNSOLVED-AUTHORITY` | live | exported authority nothing determines |
| `T-FFI-C-SYMBOL` | live | extern C symbol not an identifier |
| `T-FFI-DUPLICATE-HOST` | live | extern binds a host twice |
| `T-FFI-EARLY-ROW` | live | extern row on an arrow before the last |
| `T-FFI-IO-ROW` | live | extern writes the shorthand `IO` in its type |
| `T-FFI-JS-NAME` | live | extern JavaScript name not an identifier |
| `T-FFI-NO-HOST` | live | extern row names no host |
| `T-FFI-NONCROSSABLE` | live | extern type not crossable |
| `T-FFI-NULLARY` | live | extern nullary (no arrow) |
| `T-FFI-RESERVED-NAME` | live | extern claims a reserved name |
| `T-FFI-SYMBOL-SIGNATURE` | live | two externs bind one C symbol at different signatures |
| `T-FFI-UNBOUND-HOST` | live | extern row names an unbound host |
| `T-FFI-UNKNOWN-HOST` | live | extern binds an unknown host |
| `T-FFI-UNLABELLED` | live | extern row missing FFI |
| `T-FFI-UNNAMED-HOST` | live | extern binds a host its row does not name |
| `T-FIELD-NOT-IN-ALL-CTORS` | live | field not in all ctors |
| `T-FIELD-POSITION-DIFFERS` | live | field at different positions |
| `T-FIELD-TYPE-DIFFERS` | live | field with different types |
| `T-FILE-BOUND-VALUE` | live | function file bound inside a container or a parameter |
| `T-IMPL-KIND-MISMATCH` | live | graded instance head kind |
| `T-IMPL-MISSING-REQUIRES` | live | impl missing requires |
| `T-IMPL-TOO-SPECIFIC` | live | impl pins method-scheme var |
| `T-INCOMPLETE-IMPL` | live | incomplete impl |
| `T-INFINITE-TYPE` | live | infinite type |
| `T-INTERNAL-ORDINAL` | live | unknown module ordinal (internal) |
| `T-INTERNAL-ROOT` | live | an authority obligation left undecided when the module closed (internal) |
| `T-INTERNAL-STAMP` | live | a stamped body breaks a scope invariant (internal) |
| `T-MAIN-USED` | live | a top-level `main`, of any module and under any spelling, used by another declaration |
| `T-MANIFEST-ENTRY` | live | the manifest entry binding was not found |
| `T-MANIFEST-INVALID` | live | the publish manifest is invalid |
| `T-MANIFEST-WRAPPER` | live | no checked Async driver is selected for an executed async main |
| `T-METHOD-MISMATCH` | live | method type mismatch |
| `T-MISSING-CONSTRAINT` | live | missing constraint |
| `T-MISSING-FIELD` | live | missing field |
| `T-MISSING-SUPER-IMPL` | live | an impl requires a superinterface that no impl covers |
| `T-NO-IMPL` | live | no impl (class) |
| `T-NONREC-VALUE-LET` | live | non-recursive value let |
| `T-NOT-A-FUNCTION` | live | not a function |
| `T-OR-PATTERN-BINDER-TYPES` | live | the alternatives of an or-pattern bind a name at different types |
| `T-OR-PATTERN-TOO-MANY` | live | the or-patterns of one pattern context expand to more than 256 alternatives |
| `T-ORPHAN-IMPL` | live | an impl declared in a module that declares neither its interface nor any type constructor of its head |
| `T-PATTERN-ARITY` | live | a constructor pattern with more or fewer arguments than the constructor takes |
| `T-PHANTOM-METHOD` | live | an interface method whose type never mentions the interface variable |
| `T-RECURSIVE-ALIAS` | live | recursive alias |
| `T-REPEATED-FIELD` | live | a record construction that gives one field two values |
| `T-REQUIRES-CYCLE` | live | `requires` chain repeats a goal |
| `T-REQUIRES-DEPTH` | live | `requires` chain does not shrink |
| `T-RESIDUAL` | live | unlocated elaboration residual (`run --json` only) |
| `T-RUN-POLICY` | live | entry exceeds the policy of the run (`run --policy`) |
| `T-SIG-OVER-EXPANSIVE` | live | a signature generalises over an expansive (non-value) definition |
| `T-TARGET-CAPABILITY` | live | entry exceeds the target profile (`check`/`run`) |
| `T-TARGET-NO-BINDING` | live | reached extern not bound for the target's host (`check`/`run`/`build`) |
| `T-TARGET-NOT-PROVIDED` | live | reached built-in not provided by the target (`check`/`run`) |
| `T-TOPLEVEL-EFFECT` | live | a non-`main` top-level value whose initialiser has a non-empty effect row |
| `T-TYPE-MISMATCH` | live | type mismatch |
| `T-TYPE-TOO-GENERAL` | live | the declared signature is more general than the definition |
| `T-UNBOUND` | live | unbound var (tc) |
| `T-UNKNOWN-CTOR` | live | unknown ctor |
| `T-UNKNOWN-FIELD` | live | unknown field |
| `T-UNKNOWN-RECORD` | live | unknown record |
| `T-UNROUTED-DISPATCH` | live | unrouted dispatch (evidence hole) |
| `T-UPDATE-MULTI-CTOR` | live | record update on a multi-constructor type |
| `T-VARIANT-UPDATE-BASE` | live | a variant update `Con { v \| .. }` on a type with more than one constructor whose base `v` is not a name an as-pattern bound over a pattern of `Con` |
| `T-WRITTEN-KIND-MISMATCH` | live | a written type applied to the wrong number of arguments, or whose kind is not the one its position takes |
| `W-AUTHORITY-WHOLE-LABEL` | live | a text authority not known where it is used reaches a path or program label, which reads it as the whole label, or a text no pattern holds where a path is compared (a `..`) is passed where a pattern is taken; in a binding with no signature or in a test or property body |
| `W-BINDING-NOT-SUPPLIED` | live | `medaka build --target wasmgc/edge`: the program reaches an extern with a `bind js` clause, and the loader the build writes passes the host no bindings, so the call fails when it runs (`unsuppliedBindings`, `compiler/tools/target_check.mdk`). Located at `main`. A warning, so the exit status is unchanged |
| `W-FFI-LIB-DIR-UNUSED` | live | `medaka build`: a dependency's `[foreign-libraries]` line gives a directory the root manifest does not replace; the directory is not searched, and the note names the root line that would search it (`compiler/driver/link_libraries.mdk`). A warning, so the exit status is unchanged |
| `W-GUARD-INEXHAUSTIVE` | live | guards may not be exhaustive (exhaust) |
| `W-INCOMPARABLE-IMPLS` | live | **`⊑`-incomparable impls** (warning) |
| `W-KEEP-IR-FAILED` | live | `medaka build`'s best-effort `--keep-ir` copy could not be written; the build itself succeeded |
| `W-REGION-SITE-UNKNOWN` | live | `medaka build`: a function named as a region site (`<entry>.regions.toml`, `--regions`, or `MEDAKA_REGION_FUNCTIONS`) is not a top-level binding of the program or of the prelude, so no region is placed there: the placement is older than the program, or the name is written without its module (`compiler/driver/region_placement.mdk`). Span-less. A warning, so the exit status is unchanged |
| `W-MAIN-MISSING` | live | the entry module has no `main` |
| `W-MAIN-SHAPE` | live | `main` is declared as a function (`main () = ...`, `main x = ...`) instead of a zero-argument value |
| `W-NONEXHAUSTIVE` | live | **non-exhaustive match** (warning); also a match whose coverage search ran out of its budget (`exhaust_search`), whose message says that and names no missing case |
| `W-NONEXHAUSTIVE-CLAUSES` | live | non-exhaustive clauses of a multi-clause function; also clauses whose coverage search ran out of its budget, as for `W-NONEXHAUSTIVE` |
| `W-PACKAGE-OVERRIDE` | live | a requirement of a dependency that the root manifest replaced: one note per replaced requirement, attributed to the manifest that holds it (`check`, `run`, `build`, `check --json`, the LSP). A warning, so the exit status is unchanged |
| `W-PRELUDE-METHOD-SHADOW` | live | an interface method declared in module `M` shares its name with an implicit-prelude standalone, which becomes unreachable by its bare name in `M` |
| `W-UNREACHABLE-ALT` | live | an alternative of an or-pattern that earlier arms (or earlier alternatives of an unguarded arm) already cover (warning) |
| `W-UNREACHABLE-ARM` | live | **unreachable match arm** (warning) |
| `W-UNREACHABLE-CLAUSE` | live | unreachable function clause (exhaust) |
| `T-NO-IMPL-NAMED` | retired | never minted; the doc listed it as live |
| `T-ROW-KIND-MISMATCH` | retired | never minted; the doc listed it as live |
| `T-EMPTY-RECORD-UPDATE` | retired | a panic in tc_infer, not a diagnostic |
| `T-UNSUPPORTED` | retired | a panic in tc_infer and tc_pat, not a diagnostic |
| `T-REQUIRES-UNROUTED` | retired | `requires` evidence could not be routed; candidacy and evidence read one impl environment |
| `T-ROUTE-WORD-AMBIGUOUS` | retired | method route word was not unique; unreachable since ARCH B-2.1-g |
| `T-LOCAL-CONSTRAINED-MONO` | retired | local binding not constraint-polymorphic; never emitted by the current binary |
| `T-WASM-FILE-GRANT` | retired | wasm file grant; the wasm host confines file operations |
| `W-OPEN-GOAL-COMMITTED` | retired | committed to the first-declared match at a non-closed goal; retired by DICT-SEMANTICS 6.2 T4 |
| `T-AMBIGUOUS-ALIAS-METHOD` | retired | an alias two or more methods of one spelling are reached through, refused at the import; `docs/spec/SHADOW-SEMANTICS.md` L10(b) locates it at the occurrence `A.m`, with `R-AMBIGUOUS-OCCURRENCE`, and a program that never writes it is accepted |
| `T-AMBIGUOUS-SHADOW-DECL` | retired | ambiguous shadow declaration; the lexical ladder (`docs/spec/SHADOW-SEMANTICS.md` L2, L3) settles every bare name by scope, so no disagreement between admitted declarations is left to report |
| `W-IMPORT-METHOD-SHADOW` | retired | a selectively imported name that is also an interface method; the lexical ladder (`docs/spec/SHADOW-SEMANTICS.md` L2) answers the name by the explicit import, so there is no shadow to warn about |
| `E-MISSING-FIELD` | reserved | record-field miss; no live emit site |
| `E-DISPATCH-NO-IMPL` | runtime | no impl found at runtime dispatch (C runtime) |
| `E-APPEND-UNROUTED` | runtime | unrouted append (C runtime) |
| `E-BYTEBLOCK-APPEND` | runtime | byte-block append failure (C runtime) |
| `E-FATAL-SIGNAL` | runtime | fatal signal caught by the C runtime |
| `E-OUT-OF-MEMORY` | runtime | the allocator could not satisfy a request (reported by the C runtime) |
| `E-STDOUT-WRITE` | runtime | a write to standard output failed for a reason other than a reader that went away; reported as the program exits, which then exits 1 (reported by the C runtime) |
| `E-STDIN-READ` | runtime | a read from standard input failed (it is a directory or a closed descriptor) rather than reaching the end of input; the program exits 1 (reported by the C runtime) |
<!-- registry:end -->

---

## 1. Site inventory (by stage)

Counts are of **distinct error KINDS** (codes map to kinds, not raw sites);
raw-site counts noted where they diverge.

### Lex — `compiler/frontend/lex_scan.mdk`, `lex_number.mdk` and `lex_literal.mdk`

(Site line-numbers are not tracked here — they rot; grep `lexErrorTok` for the
live set. The kinds are the stable handle.)

| Message | Kind |
|---|---|
| `unterminated string literal` | unterminated-string |
| `unterminated block comment` | unterminated-comment |
| `invalid escape sequence '\x'` (string AND char paths — shared) | bad-escape |
| `character literal must be a single codepoint …` / `… is empty` / `… is not terminated` | bad-char-literal |
| `unexpected character 'c'` | bad-char |

Lexer errors do not reach `Diag` directly — a `TLexError` token is surfaced by
`parseResult` as a `ParseError` (the driver renders it exactly like a parse
error). So an `L-*` code must be recovered from the message or threaded from the
`RawTok`; see §3.

### Parse — `compiler/frontend/parser.mdk` (`ParseError Int Int String`, **~3 kinds**)

~36 distinct `failP "expected …"` / `PErr` messages, **all one ADT** funneled
through `failP`/`PErr`. For coding purposes they collapse to:

| Kind | Trigger | Kind name |
|---|---|---|
| general parse error | every `failP "expected …"` (~34 messages) | parse |
| unexpected EOF | `advanceR TEof` → `"unexpected end of input"` (`:178`) | unexpected-eof |
| `!=` typo | `"unexpected '!=' (did you mean '/=' …)"` (`:3508`) | bad-neq-operator |
| foreign-syntax pre-scans | `parseResult` chain: `/* */` block comment, `if … { }` brace block, `for`/`while` loop, `def`/`function` header, trailing `;` (each a pure token scan that fires only on never-valid Medaka shapes, located at the offending token) | brace-block / for-while / def-keyword / block-comment / semicolon |

(The ~34 `expected …` messages stay distinct *prose* under one code — they are
context, not separate categories. If finer codes are later wanted they can split
without breaking existing consumers, since the umbrella `P-PARSE` is stable.)

### Resolve — `compiler/frontend/resolve.mdk` (`data ResError`, **13 variants = 13 kinds**)

Already a discriminated ADT (`:68`), one `ppResError` arm each (`:1072+`):

`UnboundVariable`, `UnknownConstructor`, `UnknownType`, `UnknownEffect`,
`UnknownField`, `FieldNotInRecord`, `DuplicateDefinition`, `UnknownInterface`,
`MethodNotInInterface`, `ExternWithBody`, `PrivateNameAccess`,
`NoExportedConstructors`, `AbstractFieldAccess`, `UnknownModule`,
`AsPatternMisplaced`, `NonRecursiveValueLet`, `DuplicateBinding`,
`AmbiguousOccurrence`, `InternalExternAccess`.

`AbstractFieldAccess` is since retired: a record-head field the head's bound
constructor lacks is `UnknownField` (`R-UNKNOWN-FIELD`), or `FieldNotInRecord`
(`R-FIELD-NOT-IN-RECORD`) when another record owns the field.

(That is 19 constructors — I listed "13" loosely above; the true count is **19
resolve kinds**. Each is one code, authored in one place: a `resErrorCode`
function, §3.)

### Exhaust — `compiler/frontend/exhaust.mdk` (**1 warning kind**)

- `guardWarning = "Warning: guards may not be exhaustive"` (`:482`) — the only
  diagnostic produced standalone here (guard coverage on the raw AST).

### Typecheck — `compiler/types/tc_*.mdk` and `typecheck.mdk` (push sites / kinds + 1 warning)

⚠️ **The counts that stood here (`55 push sites / ~25 kinds`) were stale and are not
replaced with new ones** — a hand-maintained census in prose rots at the next PR, exactly
as the "Distinct-kind totals" note at the end of the code table already says. Derive them:

```sh
sed -n '/registry:begin/,/registry:end/p' compiler/DIAGNOSTIC-CODES-DESIGN.md | grep -c '^| `T-[A-Z0-9-]*` | live |'   # distinct live type codes
grep -rhoE '\bpushTypeError(Once)?(At|HelpFixAt)? [A-Za-z.]+ ("[LPRTWE]-|[LPRTWE][A-Z][a-z])' --include='tc_*.mdk' --include=typecheck.mdk \
  --exclude='*_test.mdk' compiler/types | wc -l                                  # push sites with a code (literal or constructor)
```

The sites all go through `pushTypeError` / `pushTypeErrorOnce` / `pushTypeErrorOnceAt` /
`pushTypeErrorHelpFixAt`; the one warning is a direct `setRef matchWarnings`. Distinct
kinds (enumerated from the message families):

| Kind | Representative message | Code (§2) |
|---|---|---|
| type mismatch | `Type mismatch: <a> vs <b>` (`:2273`,`:2282`,`:2952`) | `T-TYPE-MISMATCH` |
| `!` on a `Bool` | `` `!` is dereference (Ref), not boolean negation — use `not x` `` — #1739 half A repurposed `!` from boolean-not to Ref-DEREFERENCE, so the old use no longer unifies. Intercepted in `derefOp` BEFORE the `Ref a` unify, because the bare `Ref a vs Bool` mismatch it would otherwise produce says nothing about what changed. The advice is in the MESSAGE (not only `help`) because the CLI renderer prints no `help:` line — same shape as the did-you-mean precedent | `T-BANG-ON-BOOL` |
| not a function | `This expression has type <T>, which is not a function …` / `'<f>' takes N argument(s) but is applied to M.` (`inferApp` guard) | `T-NOT-A-FUNCTION` |
| method type mismatch | `Method 'm': expected type <a> but got <b>` (`:2270`) | `T-METHOD-MISMATCH` |
| no impl (class) | `no impl of Num for String`, `no impl of Sz for any type` when the interface has no impl and the goal is one open variable. The help writes the interface as the module being checked does (`impl B.Sized W`, with ``add `import b` `` first when no import names it: `writtenIfaceHere`), and names an impl the type has of another interface that declares a method of the same name (`otherIfaceNote`) | `T-NO-IMPL` |
| no impl, PARTIALLY-GROUND goal | `No impl of Conv for Wrap a b` — the same code and the same `pushNoImplError` reporter, reached from a THIRD site: the §3 residual reducer's no-match arm (`residualPredsOf` → `unroutedResidual`), for a goal whose argument vector mixes a concrete head with a still-free variable. **This arm used to be `| otherwise = []` and was SILENT** — the predicate reached neither the binding's scheme, nor any channel's check, nor a diagnostic, so `h x y = conv (Wrap x) y` gave `check` exit 0 on `h : a -> b -> String` and `run` exit 0 printing `int-bool` out of `impl Conv Int Bool`, an impl whose head is not the goal's (issue 1578). ⚠️ **The test is CANDIDACY, not the match that just failed** (`residualRefutableNow`): the goal is reported only when its RECEIVER's head is a concrete tycon — hence stable, since grounding is monotone — and no impl of that interface heads at it or is headless, so `match(IE, π)` is empty now and stays empty at every instantiation. That is DICT-SEMANTICS §4.2 OD1's *structurally refutable* population, not its *ground* one. Keying the reject on the match itself would false-reject every partially-free vector `matchStep` cannot yet decide (`Ix Int t`), which is why the two questions are separate functions. ⚠️ **The candidacy read is the graph-global `bodyImplEnvRef`, deliberately not `residualUnivRef`** — the latter is a topological PREFIX, and a reject keyed on a prefix would reject a program whose only matching impl sorts later, i.e. decide by module order (the `T-REQUIRES-UNROUTED` failure shape). Reading the global registry fails toward DEFERRAL. ⚠️ **A goal that is NOT refutable here is now deferred rather than dropped** (issue 1905, OD2) and gets its verdict at the use site through this same code — `useIx x = ix x 'z'` now infers `useIx : Ix a Char => a -> Int`, and `main = println (useIx 'q')` is rejected as `No impl of Ix for Char Char` on check/run/build, exactly as the hand-written context already was (OD6(a)). Distinct from `T-REQUIRES-UNROUTED` (an impl matches, its evidence is unreachable) and `T-REQUIRES-DEPTH` (impls matched all the way down) | `T-NO-IMPL` |
| no impl, UNDETERMINED vector | ``No impl of Ix for _ Bool: no instance of `Ix` has `Bool` in its second position, so no type for the first position can satisfy it.`` (`undeterminedNoImplMsg`) — reached from a FOURTH site: determination's reject half (`rejectUndeterminedVectors`, DICT-SEMANTICS §3 "Determination by the one unifying instance"), at a top-level group's close once its schemes are registered and at a method body's close after its last determination, where the rigid set is the instance head's variables plus the declared signature's, for a goal of arity two or more that is still open after numeric defaulting, that no instance head unifies with, whose variables the boundary all owns (none declared, none in an argument position of a member's type, none of a method body's head or signature), and that generalization does not abstract, unless a given answers it or a primary mismatch already explained one of its variables. A goal every free variable of which a member's scheme quantifies is the caller's: it enters the scheme instead (`mk () = conv (Wrap 1)` with no instance publishes `mk : Conv (Wrap Int) a => Unit -> a`, `test/dict_fixtures/determine-scheme-variable-exempt.mdk`), so only a goal with a variable in no member's type is rejected here. Each variable renders as `_`, since a letter would read as a name the program wrote. The message states the fault (no instance has that type at that position) and offers no annotation advice, because no annotation makes such a vector satisfiable. Before this site the undetermined-goal check asked such a goal per argument, and each argument alone saw one impl and was accepted, so `check` passed a vector no instance matches (#3808). A goal that defaulting closes is reported by the obligation gate under its own types instead (`No impl of Ix for Int Bool`). Located at the goal's recording site | `T-NO-IMPL` |
| no named impl | `No impl named 'x' found for …` (`:7157`) | `T-NO-IMPL-NAMED` |
| infinite type | `Cannot construct infinite type involving …` (`:2229`) | `T-INFINITE-TYPE` |
| ambiguous instance | **TWO messages share this code, at two different judgements.** (1) *undetermined variable* — ``Ambiguous instance for `C`. Cannot determine which impl; add a type annotation`` (`ambiguousImplMsg`): the constraint variable is pinned by neither an argument nor the result, and the interface has ≥2 impls, so no type guides the choice. (1) is also reached for a VECTOR goal on the call window, from determination's reject half (`rejectUndeterminedVectors`, DICT-SEMANTICS §3), at a top-level group's close and at a method body's close: a goal of arity two or more that a call to a constrained binding posed, still open after the boundary's last determination, whose variables the boundary all owns, that generalization does not abstract and no given answers, and that two or more candidates unify with (`test/dict_fixtures/determine-vector-ambiguous-two-instances.mdk`, and `determine-vector-ambiguous-method-body.mdk` at a method body). An interface method's own occurrence poses the same full-vector goal, its omitted interface positions included (`occurrenceDispatchMonos`), and gets the same verdict there (`test/dict_fixtures/method-omitted-param-ambiguous-rejected.mdk`). (2) *ambiguous overlap*, #1155/F-3c — ``Ambiguous instance for `C`. The goal `C (Pair Int Int)` matches `impl C (Pair Int b)` and `impl C (Pair a Int)`, and neither is more specific than the other. …`` (`ambiguousOverlapMsg`): the type IS determined, and the problem is that DICT-SEMANTICS §6 C1's ⊑-minimum does not exist among the matching instances. One code because both are "this predicate has no unique evidence"; two messages because the fixes are opposite — (1) wants an annotation, (2) wants the instance set changed, and telling a user with two overlapping impls to "add a type annotation" is advice they cannot act on. (2) names the competing impls, which is the whole of what makes it actionable. Distinct from `T-CONFLICTING-IMPL`, which is the DECLARATION-time (§6.1 condition (a)) rejection of the same overlap; a program can carry both, at two different sites | `T-AMBIGUOUS-INSTANCE` |
| ambiguous field | `Ambiguous field access: '.f' …` (`:3851`) | `T-AMBIGUOUS-FIELD` |
| unrouted dispatch (evidence hole) | **One code**, with one message per hole kind and row shape (`holeMessage` in `compiler/types/evidence_complete.mdk`; a method occurrence, a dictionary application and an operator site each word their kinds), for example: ``no impl of `K` is selected for this use of `k`; annotate the type it is used at`` (a method occurrence of an interface routed `RNone`); ``no impl of `JMap` is selected for this use of `jmap`: its dispatch names a type, not an impl`` (a route naming a type head, an `RKey` with no `|`, anywhere in the route; the text names no type, because the row does not carry the occurrence's receiver and the head a route names can be any position's); ``the impl selected for this use of `k` needs a dictionary that no impl or given supplies`` (an `RNone` among the selected impl's or the method's dictionaries, or nested in a route); ``this call to `f` is missing the dictionary for its `Sub` constraint: no impl or given was selected for it`` (a dictionary application with an `RNone` slot). The judgment runs once, at the graph-end drain over the solver's final evidence (`judgeEvidence`, `compiler/types/tc_stamp.mdk`), and each hole joins its module's per-module error list (`holeDiags`), so `check`, `run`, `build`, `test`, LSP and MCP all report it, the memo paths included. A module that already has errors gets none: a hole beside a type error is usually its consequence. Located at the occurrence (`EvCell.ecLoc`) or the goal's recording site. Distinct from `T-AMBIGUOUS-INSTANCE` (a goal judged at quiescence with two or more candidates) and `T-NO-IMPL` (no instance matches): here the solver finished without committing an instance or a given to a destination, so no engine may pick one at run time. The predicate, and which `RNone` shapes are legitimate final answers, is the header of `evidence_complete.mdk` | `T-UNROUTED-DISPATCH` |
| ambiguous method (admitted set) | ``'mth' is ambiguous here: 'IA' (from 'lib.pa') and 'IB' (from 'lib.pb') each declare a method 'mth', and this use does not decide which one it means; bring only one of those interfaces into scope`` (`pushAmbiguousMethod`) — `docs/spec/SHADOW-SEMANTICS.md` **S2-DECL (d)** for a **method-only** admitted set: an occurrence of a spelling that two or more admitted declarations share and that no standalone shadows (a re-export hub's two `mth`s, `import m.*` beside `import n.{I, mth}`). Ruled 2026-10-14 (sprint `the-hole-is-a-verdict`, rulings R2/R3): each admitted declaration is asked through its own parameter vector, read off its own declared method type, and its own interface's instances (`admittedSelection`, `compiler/types/tc_solve.mdk`); **exactly one** selecting an instance commits the occurrence to it, **none** is `T-NO-IMPL` (`no impl of IG or IP for W Int`), and **two or more**, or a declaration whose receiver cannot be asked (a rigid or still-ungrounded receiver, or an occurrence type its declared type does not match), is this code. The occurrence's type is inferred against the first declaration in scope, so a declared type it does not match says only which declaration came first and leaves the set undecided, in every import order. When exactly one declaration selects but it has method-level constraints (`Eq b => ...`), the same code reads ``'mth' names a method of more than one interface here ('IA' (from 'lib.pa') and 'IB' (from 'lib.pb')); the one this use selects, 'IB.mth', has method-level constraints, and a use of a name that more than one interface declares cannot supply their dictionaries; bring only one of those interfaces into scope`` (`pushUnroutableAdmitted`): an admitted-set occurrence records no method-level dictionaries. Decided at the graph-end drain, once per occurrence, by the same function the occurrence's route commits through at the drain, so an accepted occurrence always carries a committed route and its interface word. Located at the occurrence. ⚠️ Distinct from `T-AMBIGUOUS-INSTANCE` (one interface, no unique evidence) and `T-AMBIGUOUS-REEXPORT` (a VALUE name the hub exports twice). Help names the fix: bring only one of those interfaces into scope. Pinned by `test/dict_fixtures/admitted-set-two-impls-disagree-rejected`, `test/dict_fixtures/admitted-set-rigid-receiver-rejected`, `test/dict_fixtures/admitted-set-occurrence-typed-by-first-decl-rejected` and `test/dict_fixtures/admitted-set-selected-decl-method-constraints-rejected` (both import orders) against the accepting `test/dict_fixtures/admitted-set-reexport-merge-accepted`, and by `test/must_fail_fixtures/2017-reexport-hub-method-collision-order-decides` | `T-AMBIGUOUS-METHOD` |
| `main` used by a binding | `` `main` is the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own binding and use that from `main` and here ``, or for another module's `main` `` `amain` is the `main` of module `a`, the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own exported binding in `a` and use that instead `` , or for `main`'s own body `` `main` is the program body, not a value: it is never initialised, so its own body cannot use it; to run the body again, move it into a function and call that function from `main` `` (`mainUsedMsg`, `compiler/types/value_main.mdk`) — language-design I4: a `main` in any module is never initialised, so a read of it by any declaration, its own body included, under its own name, a name an import binds to it, or `A.main`, would see no value. A read inside `main` is typed at `main`'s type, and with no value behind it every engine failed on it (`let x = main` then `x + 1`). Located at the reference (`mainUseSite`). Produced once per module at the end of its check (`tc_module`, beside the initialisation rules), from the spellings `mainSpellingsOf` (`compiler/types/tc_init.mdk`) derives. No machine-applicable `fix`: the repair is to move the shared value into its own binding and have `main` and the other binding both use it | `T-MAIN-USED` |
| ambiguous re-exported value | ``Ambiguous `g` imported from `lib.hub`. Defined in lib.pa and lib.pb`` (`ambigReexportMsg`) — a module IMPORTS a bare VALUE name that the named dependency exports under **two different definitions**, which is what a re-export hub (`export import lib.pa.*` + `export import lib.pb.*`) makes of one spelling. Before this code the importer silently took the first, so which function ran was decided by the ORDER OF THE HUB'S TWO `export import` LINES — a semantically null edit moving the program's printed value from `2` to `10` at exit 0 on every verb, `check --json` included (issue 1675, S0). ⚠️ IDENTITY, not module id, is the discriminator: the rows are deduped on the whole `(definer module, name at the definer)` pair, so a DIAMOND — one definition reached through two re-export hops — is ONE denotation and stays legal. ⚠️ The dependency's OWN declaration SETTLES the name rather than participating (`ambiguousExportRows`' `mid` test), matching `graphPubDefiners`' "declared names come first" and resolve's `keepAmbiguous`, which drops any name with a same-module top-level value shadow. Reported **at the import decl** (that is where the location points and where the fix belongs) but keyed on an **OCCURRENCE**: the name is rejected only where the importing module actually WRITES it, in the spelling its import form binds it under — bare for `import m.*` and for a selective `{g}`, alias-qualified (`A.g`) for `import m as A` (`ambiguousAdmitted`, `moduleRefNameSet`), and only where its scope leaves that spelling to several declarations (`scopeAmbiguous`): an explicit import of the name answers over the wildcard. A hub that re-exports a colliding name an importer never mentions does NOT reject that importer; the hub ITSELF stays legal either way (the decided USE-SITE ambiguity model; issue 1070's reject-at-declaration remedy is superseded). ⚠️ The occurrence narrowing does not launder the collision through a silent hop: `reexportDefiners` takes a wildcard `export import`'s rows WHOLESALE, so a module re-exporting the hub without mentioning the name carries the ambiguity into its own export table and the first module downstream that writes it is rejected there. An alias-qualified method follows the same rule: its ambiguity is `R-AMBIGUOUS-OCCURRENCE` where it is written (SHADOW-SEMANTICS L10(b)). ⚠️ Distinct from `R-AMBIGUOUS-OCCURRENCE`, which fires on ≥2 IMPORTED SPELLINGS in one scope and cannot see this — a hub is ONE provenance, and the collision lives inside its export table | `T-AMBIGUOUS-REEXPORT` |
| unknown field | `Unknown field: f` / `Field f does not belong to record R` (`:2985`,`:3720`) | `T-UNKNOWN-FIELD` |
| field not in all ctors | `Field 'f' is not declared by every constructor of 'T': constructor 's' has no 'f'. A 'T' value carries no constructor tag, so '.f' cannot be resolved; match on the constructor instead` (`fieldNotInAllCtorsMsg`, `:10579`) — #1468/F1: a field access `.f` where `f` is declared by SOME but not ALL constructors of `T`, so no fixed slot exists across every value of the type. Distinct from `T-UNKNOWN-FIELD` (no constructor declares `f` at all) and `T-ABSTRACT-FIELD` (the field exists but is not exported) | `T-FIELD-NOT-IN-ALL-CTORS` |
| field at different positions | `Field 'f' is at different positions in the constructors of 'T': it is field 1 of 'A' but field 2 of 'B'. A 'T' value carries no constructor tag, so '.f' cannot be resolved; match on the constructor instead` (`fieldPositionDiffersMsg`) — #1465/#3726: a field access `.f` where EVERY constructor of `T` declares `f`, but two of them at different declaration-order positions. Both emitters read `.f` at the selected constructor's index with no tag test, so a value built by the other constructor reads the wrong slot. The same guard as `T-FIELD-NOT-IN-ALL-CTORS` (`ctorFieldConflict`), which wins when a constructor also withholds `f`; a field every constructor declares at ONE position stays legal | `T-FIELD-POSITION-DIFFERS` |
| field with different types | `Field 'f' has different types in the constructors of 'T': it is 'Int' in 'A' but 'String' in 'B'. A 'T' value carries no constructor tag, so '.f' cannot be typed; match on the constructor instead` (`fieldTypeDiffersMsg`) — #3726: a field access `.f` where every constructor of `T` declares `f` at ONE position, but two of them with different types. The access is typed by the selected constructor's declaration with no tag test, so a value built by the other constructor reads its slot at the wrong type (a `String` read as an `Int` printed a heap address at exit 0). Types are compared over the declaration's own parameters, so `data T a = A { x : a } \| B { x : a }` stays legal. The same guard as `T-FIELD-NOT-IN-ALL-CTORS` and `T-FIELD-POSITION-DIFFERS` (`ctorFieldConflict`), which win when a constructor also withholds `f` or places it elsewhere | `T-FIELD-TYPE-DIFFERS` |
| record update on a multi-constructor type | `Record update of 'f' is not supported on 'T': it has more than one constructor (A, B), and the type does not say which one the value holds. Match on the constructor and build the new value in its arm, e.g. 'A { y } => A { f = ..., y }'` (`updateMultiCtorMsg`; the example lists the selected constructor's other fields, or `...` when it has none) — #3727/#3726: `{ v \| f = e }` whose receiver's declaring type has two or more constructors, WHATEVER the field offsets. Both emitters rebuild the update as the constructor the typechecker selected and never read the receiver's tag, so a value of any other constructor comes back as the selected one. `Con { v \| f = e }` names its constructor and is not covered by this code | `T-UPDATE-MULTI-CTOR` |
| missing field | `Missing field f in construction of record R` (`:3732`) | `T-MISSING-FIELD` |
| abstract field | `'T' is exported abstractly; its field 'f' …` (`:3812`) | `T-ABSTRACT-FIELD` |
| unknown record | ``unknown record type `R` `` (`:2958`,`:3906`). A field-less record head whose bound constructor is not that record (another import's positional constructor of the spelling, or an own positional one) is reported by it too, the check being `lookupHeadRecord` (`compiler/types/tc_term_env.mdk`); a head that writes a field the bound constructor lacks is judged by resolve instead (`R-UNKNOWN-FIELD`, or `R-FIELD-NOT-IN-RECORD` when another record owns the field) | `T-UNKNOWN-RECORD` |
| unknown ctor | `Unknown constructor: C` (`:3010`) | `T-UNKNOWN-CTOR` |
| unbound var (tc) | `Unbound variable: x` (`:3911`) | `T-UNBOUND` |
| missing constraint | `Could not deduce 'Eq a' … add 'Eq a =>'` (`:9628`). Also `Could not deduce 'Pick (List a) (List Int) (List Int)' from the signature of 'f'. Its body requires it, and an instance matches it only if 'a' is a specific type, but the caller chooses 'a'. …` (`sigVarGoalMsg`): a body goal that an instance head matches only by binding a declared signature variable (DICT-SEMANTICS §3, "Signature variables in every matcher") | `T-MISSING-CONSTRAINT` |
| recursive alias | `Recursive type alias \`x\`` (`:2661`) | `T-RECURSIVE-ALIAS` |
| alias arity | ``type alias `Pair` takes 1 argument but is applied to 2``, at the alias as written, once at each place that writes it | `T-ALIAS-ARITY` |
| row in non-row-kinded slot | `A row <…> was written here, but this type-argument position isn't row-kinded — it expects an ordinary type, not an effect row. …` — a bare row atom (`<Stdout>`, #997) or the pre-#997 degenerate `(<Stdout> T)` spelling used as a type argument whose declared parameter kind is `Type`, not `Row` (`List <Stdout>`, `data Holder = Holder <Stdout>`). Before #997 this was a parse error; `fromAstTypeE`/`reqTyToMono` still fall back to an inert `Unit` Mono after pushing the error so inference can continue. **The MIRROR direction shares this code** (#1094): ``The type `Int` was written here, but this type-argument position is row-kinded — it expects an effect row, not an ordinary type. …`` — an ordinary type written into a *row*-kinded slot (`Box Int Int` where `Box`'s first parameter has kind `Effect`), which `rowArgOf` used to coerce silently to `<>`. Same rule, opposite seam, so it takes the same code rather than half-applying the decided `T-ROW-KIND-MISMATCH` → `T-EFFECT-KIND-MISMATCH` rename (EFFECTS-SEMANTICS §6.4, §6.9 Q2) at one site out of three; `rowArgOf` likewise falls back to an inert `pureRow` | `T-EFFECT-KIND-MISMATCH` (renamed from `T-ROW-KIND-MISMATCH` per EFFECTS-SEMANTICS §6.4, with `kindName KRow` now rendering `Effect`). ONE code for every seam of the declared-kinds rule (§6.9 Q2 resolved): the use-site row-in-Type-slot / type-in-Effect-slot checks above, and — from `checkDeclaredKinds`, §6.4/§6.5 — an UNANNOTATED parameter used as an effect row (`unannotatedRowParamMsg`, the compulsory-migration case), a declared `(p : Type)` used as a row, a declared `(p : Effect)` used as an ordinary type, an Effect-bearing arrow kind on a data/alias head, an unannotated interface parameter the methods use as an effect-indexed constructor (`unannotatedGradedParamMsg`), a declared interface slot the methods use as a row, `(p : Effect)` on an interface parameter, and a `requires` clause whose parameter kinds disagree with the superinterface's (`requiresKindMsg`, same module). It also reports a row that leads the type of an annotated expression, `(e : <Stdout> Unit)` (`annotationRowMsg`): the expression is no function, so the row would bound nothing |
| effect leak | effect-leak message (`:906`) Since #821 the same code also carries `joinMismatchMsg` ("Effect rows … cannot be made equal: each carries an effect variable the other side has no room for") from `unifyJoinRows` in ARROW mode (`closedJoinMismatchMsg`, "… `<Clock>` is closed, so it has no room for the effect variable of …", where one of the rows ends in no variable): a rigid member (a method effect variable of the impl body being checked) left over on one side with nothing flexible to absorb it — the #825 shape, a callback's row stored under a pure arrow. Since #2557 it also carries the arrow-row unifier's CLOSED~CLOSED verdict: `closedRowMismatchMsg` ("Effect rows <IO> and <> cannot be made equal: these two values must have one type, and their rows meet at a position where a row is neither widened nor narrowed …") from `closedRowEqCheck` — two written rows with different atoms (modulo the `IO` alias) equated by ordinary unification, with no expected/actual role to license a direction (the arm used to be a silent no-op, which let `coerce : a -> a -> a` equate two callbacks whose PARAMETER rows differ and hand one closure's declared type to the other's body). A seam that knows its direction (`unifyInto`: a call argument, a signed body, a supplied field, an annotated expression, an impl method) checks such a pair directionally instead and reports the ordinary leak message at a covariant position or `contraRowMsg` ("Function whose parameter admits only <> used where one whose parameter admits <IO> is expected …") at a contravariant one. With a target profile selected (by `--target` on `check` or `run`, else the manifest's `[target] profile`), `IO` is the join of the host labels that profile grants (`docs/spec/EFFECTS-SEMANTICS.md` §7), so an `<IO>` definition performing a label the profile withholds is this error at the performing site, and a leak message naming `IO` on a profile that grants less than all eleven labels adds ``; `IO` on `wasmgc/node` is <Clock, Env, …>`` (`ioJoinClause`) | `T-EFFECT-LEAK` |
| function file bound inside a container or a parameter | Changing the file authority of a packed function would require installing a runtime confinement wrapper inside the container. Annotate the function with the required bound before packing it; the check also covers produced-value joins and composition. A function's parameter is the same kind of position: a function passed where its callback parameter would take a different file bound is rejected, and the remedy is to annotate the callback with the bound it is used at where it is written. | `T-FILE-BOUND-VALUE` |
| effect index mismatch | `Effect index mismatch: <Stdout> vs <>. An effect row written as a type argument is invariant — the two rows must be EQUAL, not merely compatible …` — two index rows with **nothing left to solve** meeting in an `Effect`-kinded type-ARGUMENT (index) slot: either both CLOSED (`quiet : Box <> Int = (loud : Box <Stdout> Int)`) or both already ending in the **same effvar cell** with differing prefixes (`launderBox : Box <Stdout \| e> a -> Box e a`). EFFECTS-SEMANTICS §9 "Index fidelity": an index is INVARIANT, so no direction of the row order `≤` is licensed there (a contravariant index is writable — `data Sink e = MkSink ((Unit -> <e> Unit) -> Int)` — so widening in *either* direction launders). Distinct from `T-EFFECT-LEAK`, which is an ARROW's latent row meeting a bound and *is* sub-effected via re-open; the arrow message would read as a lie here because nothing is performed at the point of mismatch. An index row that still has a **metavariable to solve** is NOT diagnosed and unifies through the ordinary row arms — open~closed binds the tail to the exact difference (instantiation, not interchange: `mkPure : a -> Async <> a`), and two DISTINCT open tails unify to their join, which is the most general row equal to both. #1094 Since #821 `unifyJoinRows` in INDEX mode reports the same code with `joinMismatchMsg` when a join's rigid member has no counterpart | `T-EFFECT-INDEX-MISMATCH` |
| effect param | `Invalid effect parameter on <L>: …` / host-pattern (`:972`,`:993`). Also the Product axis schema (2026-09-25): `a Product label declares its axes: `effect L Product (Host : Prefix, Method : Set)`, the first axis being the one a bare literal lifts into` (a `Product` declared without axes), `only a `Product` label declares axes`, `axis 'X' of label 'L' names the domain 'D'; an axis is drawn from `Prefix` or `Set``, and at a written product `unknown product axis 'X' (declared axes: …)` / `axis 'X' takes a prefix pattern, not a set` — the schema is the label's, read from its declaration (`registerEffectDomain`), never a fixed `Host`/`Method`. The declaration's own diagnostics are located at the declared label (`DEffect` carries the span), not at whatever span the module's last inferred expression left. The rule is one pure function, `effectParamProblems`; the typechecker reports each problem at the atom and `check-policy` refuses a policy-file entry that has one (`decodeWrittenParam`), so a policy is read as a source atom is. Source alone refuses a `*` before an element's last character (`wildcardProblems`), giving the pattern up to that `*` and an exact element as the two spellings: an element derived from a value may hold one, and a manifest is accepted back as a policy | `T-EFFECT-PARAM` |
| authority not admitted | `Binding 'f' reaches "/etc/x" where only p is admitted: p is an authority the caller chooses, so a body may forward the named argument or use it in an operation that keeps its authority, never reach a value it does not derive from; an extension of it is the whole domain …` / `… where its declared bound admits only "cfg/*". Stay within the declared bound, or widen it …` / `… where only "cfg/*" is admitted: "cfg/*" is not a written bound but what this binding's other uses of the same authority determined together …` (`reportAuthorityPast`; the third wording when the obligation's upper term was recorded as a flexible variable the scope has since solved, `esfWrittenUpper`, so the bound named was never written) Located, when the obligation came from a row check, at the first site inside the expression that posed it, or inside the body it judges, that performed the label at an authority outside the bound it was admitted at (`effectSitesRef`, recorded per site by `performEffect`, chosen by `effectSiteOf`), else at that expression; otherwise at the argument. One obligation reports once: identical `lower ⊑ upper` pairs from two sites are one defect (`distinctFailures`), and the same (code, span, message) is never recorded twice (`pushTypeErrorAt`) — an obligation `α ⊑ q` the scoped solver could neither prove nor hand outward (EFFECTS-SEMANTICS §4.1). `α` is the argument's abstraction at an application into a qualified domain `String @q` (a literal, a `++` on a constant left operand, a branch join, a let-bound value, else the domain's top, rendered "the whole domain"); `q` is a signature's named binder (rigid inside its body) or a written bound. A flexible authority variable is never reported: it takes the join of its lower bounds first (`solveOwnedAuthorities`), and one owned by no binding — a value binding kept monomorphic by the value restriction — is solved over every use of the module before it is decided (`closeRootAuthorities`). The wording follows the bound's shape: against a named binder the remedy is to derive the value from the argument (at a pattern-ranging binder it is the help, and where a local function lost the bound the help names that function, `localFunctionHelps`), against a written bound to stay within or widen it, and against an existential a pattern opened (`openedAuthvarsRef`) it says so — `… is the authority of the value this arm or clause opened …` — since no caller chose it A path that the printed bound seems to admit is refused with the reason (`pathRefusal`): a `..` after a named directory, or a last component `.` or `..`. A `T-EFFECT-LEAK` says the same. | `T-AUTHORITY` |
| authority binder type | `Named argument 'k' has type `Int`, but an effect atom names it as an authority: only a `String` argument can determine an effect's parameter …` (`binderTypeMsg`) — the named parameter of a `(k : T) -> <L k> …` arrow is referred to by an atom but `T` is not `String`; and `Named argument 'n' has type `Int`, but a qualifier names it as an authority …` (`qualifierBinderTypeMsg`) — the same for a qualifier, alone or joined (`String @(a \| n)`), located at the qualifier; it was dropped silently; and `Named argument 'x' has type `Int`, but it is written with a domain …` (`binderDomainTypeMsg`) — a written binder domain `(x : Int @Store)` on a non-`String` binder, located at the domain | `T-AUTHORITY-BINDER` |
| wasm file grant — **RETIRED; NEVER EMITTED BY THE CURRENT BINARY** | retired: the wasm host confines file operations (WASM-SEMANTICS §3 Confinement) | `T-WASM-FILE-GRANT` |
| tight qualifier | `an authority qualifier is written with a space before the `@`: `String @p`` — a parse error at the adjacent `@` (the lexer's `TAsAt`); the spaced form is the only qualifier spelling (ratified 2026-09-24) | parse error |
| authority binder domain | `Authority 'p' is used at labels from different domains (a path prefix, a name set and each Product schema are different kinds of authority) …` (`binderDomainMsg`, `reportBinderDomains`; two Prefix labels that compare in different orders, paths, program names or text, are different domains too, and `binderOrderMsg` names the two orders) — one binder, whatever binds it (a named argument, an `Authority`-kinded index slot, or a data or alias parameter declared `(p : Authority L)`), is used at labels of different domains (`<FileRead p, Env p>`, `Handle p -> <Env p> Int`: Prefix and Set; two Product labels whose schemas differ). Two Prefix labels (`FileRead`, `Net`) are one domain, as are two Product labels declaring the same schema, so a value may serve both. Located at the signature. The same code reports the other two ways an authority fails to have exactly one domain: `The qualifier names 'a', but no binder domain, effect atom or index in this signature names 'a', so its authority has no domain …` (`binderNoDomainMsg`) — a qualifier `String @a` naming a `String` argument that no written binder domain (`(a : String @Store)`), atom or index slot of the signature gives a domain, which would otherwise bound nothing and be dropped silently; and `The joined qualifier @(a \| b) joins authorities from different domains …` (`joinDomainMsg`). Both located at the qualifier (`TyQual` carries its span) | `T-AUTHORITY-DOMAIN` |
| authority kind | four messages, one rule (EFFECTS-SEMANTICS §4.1, §6.1–§6.4): a name or term is used at the wrong sort. `'p' is used as an authority, but nothing binds it as one …` (`nameNotAuthorityMsg`, from `reportUnboundAuthorityNames`) — an atom parameter `<L p>` or a qualifier `String @p` names a type variable written to its left (resolve admits any name to the left; the KIND is the typechecker's); the same use of an argument of a function type inside the signature says that only the signature's own arguments bind an authority (`nestedBinderMsg`), and of an argument of a data field's type that the type needs an `Authority` parameter (`fieldBinderMsg`, code `T-AUTHORITY-DOMAIN`); `'p' is an authority binder, but it is used here as a type …` (`authorityAsTypeMsg`) — an `Authority`-kinded index name in a `Type` slot (`Handle p -> List p`); `'p' is a type variable, but this argument slot is `Authority L` …` / `` `Int` is a type, but this argument slot is `Authority L` …`` (`typeVarAsAuthorityMsg`/`typeAsAuthorityMsg`, from `authArgOf`) — a `Type` occupant of an `Authority`-kinded slot; `` The authority term `"cfg/*"` is written where a type goes …`` (`authorityTermAsTypeMsg`) — a written term (`*`, a literal, a set) outside an `Authority`-kinded slot; and from `checkDeclaredKinds`, a head's `(p : Authority L)` used as a row tail or as a type in a field (`authorityParamAsRowMsg`/`authorityParamAsTypeMsg`), or `(p : Authority L)` on an INTERFACE head (`ifaceParamAuthorityKindMsg`), which this increment does not index; and `` `Authority L` ranges over the domain the label declares, but `L` declares none …`` (`authorityAtomicLabelMsg`, `checkAuthorityKindLabels`) — `Authority L` over an atomic label, `IO` included, on any head or existential binder, located at the label. The authority peer of `T-EFFECT-KIND-MISMATCH` | `T-AUTHORITY-KIND` |
| authority index mismatch | `Authority index mismatch: "a/*" vs "b/*". An authority written as a type argument is invariant, so the two indices must be EQUAL, not merely one within the other …` (`authorityIndexMsg`) — two authority terms meeting in an `Authority`-kinded argument slot (`Handle "a/x"` where `Handle "a/*"` is expected, `Handle p` where `Handle "a/*"` is) when neither side is a flexible variable that substitutes (`unifyIndex`). The equality is recorded as two exact halves (`wantAuthorityWith True`, `awExact`), so a failure reads as an index mismatch rather than a row bound and the two halves are one report (`distinctFailures` keys them unordered; the message orders the two terms, so `pushTypeErrorAt` records it once). The same code reports an index-row coverage failure (`Authority index mismatch: ("data/x" | d) is not covered by d …`, `authorityCoverMsg`): when one side of an effect row written as a type argument has a flexible tail, the other side's uncovered atoms must lie within it, a ⊑ obligation, not an equation (`wantIndexCovered`). The authority twin of `T-EFFECT-INDEX-MISMATCH` (EFFECTS-SEMANTICS §6.4) | `T-AUTHORITY-INDEX-MISMATCH` |
| pattern slot filled by a non-pattern | four messages, one rule (EFFECTS-SEMANTICS §2.3, §4.1, §6.1): a binder written `@L*` or a parameter of kind `Authority L*` ranges over the patterns of `L`'s domain only, so nothing that may stand for an exact element may fill it. `` `"data/app.db"` is an exact element of `FileWrite`'s domain, but it fills an `Authority FileWrite*` slot, which takes only patterns … Write the least pattern that holds it, `"data/app.db/*"`, or the whole domain, `*` `` (`exactInPatternSlotMsg`, from `authArgOf`) — a written literal in a pattern slot, alone or in a join, located at the written term; `` 'dir' ranges over every authority of `FileWrite`, but it fills an `Authority FileWrite*` slot … Declare 'dir' pattern-ranging, `(dir : String @FileWrite*)` on a named argument or `(dir : Authority FileWrite*)` on a type parameter `` (`ordinaryInPatternSlotMsg`, from `authArgOf`) — a written binder without the `*` (a named argument, a head parameter, an existential binder) in a pattern slot, located at the signature or the constructor's fields; a bare signature variable is never reported, since it takes the range of its slots (`binderIsPattern`); `` `Authority M*` ranges over the patterns of `M`'s domain, but `M` is not a path-prefix domain … drop the `*` `` (`patternDomainMsg`, from `checkAuthorityKindLabel` and `checkBinderDomain`) — a `*` on a `Set` label or a `Product` whose primary axis is `Set`, where the only pattern is the whole domain, located at the label; and `` A pattern-ranging authority index (an `Authority L*` slot) is equated with "data/app.db", which is not a pattern … `` (`patternIndexMsg`, from `substituteIndex`) — an index equality between a pattern-ranging flexible index and an exact element or a rigid binder over the whole domain. A written term outside the range is read as the least pattern above it after the report (`kindArgMono`), so one written exact index is one report | `T-AUTHORITY-PATTERN` |
| phantom authority index exported | `Constructor 'Leak' of public type 'Leak' carries its authority parameter 'p' in no field, so applying it from another module would invent an authority nothing proves. Export 'Leak' abstractly (`export data`, constructing it only here), or give 'Leak' a field that carries 'p' …`, or, for a parameter a field names only beside another term (`String @(p | "b.com/*")`), `… names its authority parameter 'p' only inside a join, which carries none of its terms …` (`phantomExportMsg`, `checkPhantomAuthorityExport`) — a `public export data` with an `Authority` parameter has a constructor none of whose fields CARRIES it (`tyCarries`: a qualifier `String @p`, a tuple holding one, or an index of a head whose every constructor carries that parameter, through a type parameter that the head holds; `List (Handle p)` and an arrow carry nothing, since `[]` and an idle closure inhabit them at every index; a head whose constructors an importer cannot apply is trusted, a builtin container carries nothing). Applying such a constructor proves nothing about its index, so it is a proof source only in its declaring module, which is trusted as an extern's row is (§4.1: an unrestricted constructor cannot invent κ); exporting it hands that trust to every importer. Located at the constructor's name | `T-AUTHORITY-PHANTOM-EXPORT` |
| exported type or effect row nothing determines | `exported binding 'cell' has the type 'Ref (List _)', and nothing in this module determines the part shown as '_'; an importing module cannot determine it` (`openExportMsg`, `closeExports`) — a binding exported from its module whose type or context holds a type variable of a value the value restriction keeps monomorphic, still open when every body of the module is read and numeric literals are defaulted (HM-CORE-SEMANTICS §1, clause 6). Where the variable is that of another value the binding reads, the message names that value (`…, which belongs to the value 'priv'; …`). The help writes the signature to give that value, with a `_` at each open type and each open effect row (`cell : Ref (List _)`), and for a value of function type offers a parameter instead. Each variable is reported once, at the first exported binding that holds it; the goals on it are this report, not separate `T-AMBIGUOUS-INSTANCE` ones, and importers use the binding at a type of their own. Located at the binding's body. An effect row nothing determines is refused the same way unless it stands only at covariant positions, where the published scheme quantifies it (`r : Ref (Option (Unit -> <_> Unit))` is refused). An input of a REPL session is not judged: the session refuses to keep it | `T-EXPORT-OPEN-TYPE` |
| existential escapes its scope | `The existential authority 'p' escapes the arm or clause that opened it: its value, or something outside it, carries a type at that authority, which nothing outside can name …` (`existentialEscapeMsg`, `closeExistentialScope`) — a match arm or a function clause whose pattern opened a constructor's existential binder (`AnyHandle (p : Authority L) (Handle p)`) let the opened authority reach its own value type (`AnyHandle h => h`, `Handle κ` in the result), or something older than the scope (a clause parameter written through a `Ref`, an enclosing binding's variable), detected by the level discipline: the scope runs one level deeper and the opened cells are raised to it, so any binding into an older variable lowers them. The level is above every open one once the arm has ended, so a goal decided later is held to the same rule, and a goal at the authority that a scheme would carry is refused at its site (`openedGoalMsg`). A row the scope performs at the authority is not an escape: it is checked against the enclosing declaration like any row (rigid: only the label bare admits it) and an inferred row publishes it as the domain's top. Located at the arm's or clause's body | `T-AUTHORITY-ESCAPE` |
| exported authority nothing determines | `Exported binding 'partial' has an authority in its type that nothing in this module determines: it belongs to a value the value restriction keeps from being generalized (this binding or one it uses), so no use in an importing module can supply it …` (`reportUnsolvedExport`) — a binding exported from its module (`exportedValueNames`) whose published type or residual context holds an authority cell of a value the value restriction keeps monomorphic (`partial = rdIn cfg`, or a function that uses it), which the module root could not solve from the module's own uses (`exportedRootCells`; EFFECTS-SEMANTICS §4.1). Each cell is reported once, at the first exported binding that holds it. A private binding takes the empty authority instead; an exported one would fix a guess before any importer exists. The obligations over that cell are this report, not separate `T-AUTHORITY` ones. Located at the binding's body | `T-EXPORT-UNSOLVED-AUTHORITY` |
| existential opened outside a scope, or updated in part | `This pattern opens the existential authority 'p', which only a `match` arm or a function clause can scope: the arm or clause ends where the authority's uses must end …` (`existentialScopeMsg`, `refuseOpenedExistentials`) — a `let`/`do`/block pattern (`let AnyHandle h = a`) names a constructor with an existential binder: the rest of the block has no end to check the escape at, so the opening is refused rather than the authority left to leak into the block's bindings (the same rule GHC states as "my brain just exploded"). Located at the pattern site. The second wording, `Updating 'Two' replaces a field under an existential authority binder, but not every field that mentions the binder (a, b) …` (`partialExistentialUpdateMsg`, `updateAuthority`): a record update that replaces some but not all of the fields under one existential binder, which would leave the binder naming two values at different authorities; replacing them all repacks at the replacement's own index, replacing none leaves the binder untouched | `T-AUTHORITY-EXISTENTIAL-SCOPE` |
| extern row missing FFI | `Foreign declaration 'f' does not name the 'FFI' effect in its result row. Every user-declared 'extern' is a foreign call, so its declared row must say so: write '<FFI "c">' … joined with whatever else the row already names …` (`ffiUnlabelledMsg`) — F1 (epic #2070): a user-declared `extern` whose terminal result row omits the `FFI` label, in EVERY shape — a written `<Net "a.com/*">`, a bare `<>`, or no row at all. It replaces a SILENT REWRITE: `userExternSchemes` used to add the atom whenever it was missing, so the row in the source and the row the effect system enforced were two different rows and a signature could not be written honestly and believed. Located at the signature's first located head (`firstTyLoc`), because the offending row may not exist to point at. The row is read by `ffiDeclaredRow` (`types/tc_foreign.mdk`), which expands an alias at every step of the arrow spine, so a return-position alias (`type Eff r = <FFI "c"> r; extern f : Int -> Eff Int`) names the label it expands to (#3638); the rule and its message live in `types/ffi_bindings.mdk`. Gated on the same `ffiStampMode` ownership Bool as `T-FFI-NONCROSSABLE`: a stdlib-owned program's catalog IS the effect vocabulary. A program's own `extern` spelled like a catalog name is a foreign declaration like any other, and shadows the builtin in its scope (#5235). A nullary `extern k : Int` is the SIBLING arm `T-FFI-NULLARY`, not this one: it has no row to be missing a label from | `T-FFI-UNLABELLED` |
| extern type not crossable | `Type 'List Int' cannot cross the foreign-function boundary in extern 'f'. A foreign declaration may only mention Int, Float, Bool, Char, String, Unit, U8, U16, U32, U64, I32, I64, or Array Int …` (`ffiNonCrossableMsg`) — #2074: a user-declared `extern` naming a type outside `compiler/FFI-ABI.md` §1's CLOSED crossable set at any param or result position. A different axis from `T-FFI-UNLABELLED` (which row is declared, not which types cross); one signature can honestly earn both | `T-FFI-NONCROSSABLE` |
| extern nullary (no arrow) | `Foreign declaration 'k' has no arrow in its signature, so it declares a foreign VALUE rather than a foreign call. Medaka cannot express that: an effect row lives on an arrow's result, so there is nowhere to write the required '<FFI "c">' label, and the emitter has no lowering for a foreign value — it would hand you a function pointer where a value is expected. Declare it as a call instead: 'extern k : Unit -> <FFI "c"> T', invoked as 'k ()'` (`ffiNullaryMsg`) — S0-2 of the `ffi-lower-and-link` review round. The `None` arm of `ffiDeclaredRow` (formerly `ffiRowHasFFITy`), which USED to fall through to a pass; while it did, the #2074 emitter still lowered the name as a foreign call (`emitVar`'s `isFfiExtern` arm → `emitFfiEtaClosure`) and an `Int`-typed name evaluated to an eta CLOSURE POINTER at exit 0, where before that lowering the program died loudly with `unbound variable` ([W-QUIETER]). Same gating and same builtin-name exemption as `T-FFI-UNLABELLED` — it is that rule's other arm, not a separate loop. ⚠️ CLOSES #2106 (how a nullary extern *would* spell a label). The `ffi-boundary-honesty` sprint measured the alias-wrapped spellings this rule was thought to miss — `type A = Int; extern k : A` and `type A a = Sh a => Int; extern k : A Int` — and both produce the byte-identical `T-FFI-NULLARY` diagnostic the plain `extern k : Int` spelling gets, via the same path (`expandAliasHeadTy` unwraps both alias shapes to a bare `TyCon` before `ffiDeclaredRow` matches). The design question resolves as *there is no spelling and none is needed*: an effect row lives on an arrow's result, so a nullary foreign declaration is refused rather than labelled, and `extern k : Unit -> <FFI "c"> T` is the whole answer. Pinned by `ffi_nullary_alias_direct_reject.mdk` / `ffi_nullary_alias_constrained_reject.mdk` in `test/effect_builtin_param_domain_test.mdk` | `T-FFI-NULLARY` |
| extern claims a reserved name | `Foreign declaration 'nilWord' claims a reserved name: its C symbol 'mdk_nil' is in the 'mdk_' prefix, the runtime's own C symbol namespace …` (`ffiReservedMsg`, `types/ffi_bindings.mdk`) — S0-4 of the `ffi-lower-and-link` review round. Judged on the C symbol the declaration binds (`externBindings`: its `bind c` clause, or with none its Medaka name), not on the Medaka name: `extern mdk_shim … bind c "shim"` is accepted and `extern nilWord … bind c "mdk_nil"` refused. Located at the binding (`ebLoc`; the declaration's `edLoc` for an implied one). UNCONDITIONAL: no signature test (a *mismatched* signature was already loud — clang rejects the conflicting `declare` — while the silent half is the MATCHING one, which for an allocator- or cell-shaped internal is heap-corruption-shaped, not merely a wrong value). The names the desugarer writes (`__setRef__`, `__fallthrough__`) are refused the same way, at any type | `T-FFI-RESERVED-NAME` |
| two externs bind one C symbol at different signatures | `foreign declaration 'b' binds the C symbol 'labs' as 'Float -> Int', but 'a' binds it as 'Int -> Int'; one C symbol is one C function …` (`ffiSymbolSignatureMsg`, `types/ffi_bindings.mdk`). Program-wide: the first declaration checked owns the symbol, and one in another module is named with its module. Signatures are compared by the type heads the marshalling reads, so two that agree are accepted. Located at the later binding (`ebLoc`). Same gating as `T-FFI-UNLABELLED` | `T-FFI-SYMBOL-SIGNATURE` |
| extern row names no host | `Foreign declaration 'f' names 'FFI' with no host in its result row; the parameter is a host, 'c' or 'js', optionally followed by '/' and a library: write '<FFI "c">' for a C function` (`ffiNoHostMsg`, `types/ffi_bindings.mdk`) — a foreign-call `FFI` atom in a user extern's DECLARATION row whose parameter is not `HOST` or `HOST/LIBRARY` with HOST in {`c`, `js`}: bare `<FFI>`, a library alone (`<FFI "libm">`, fix-it `<FFI "c/libm">`), or a bound's pattern (`<FFI "c*">`, fix-it `<FFI "c">`). Declaration rows only: a bound compares parameters as text, so `"c*"` stays legal there and admits `"c"` and `"c/x"`. Located at the declaration (`edLoc`). Same gating and catalog-name exemption as `T-FFI-UNLABELLED`; a label declared with `effect FFI` is not checked | `T-FFI-NO-HOST` |
| extern row names an unbound host | `Foreign declaration 'f' names the 'js' host in its result row but has no 'js' binding; add an indented 'bind js "<name>"' line under its signature` (`ffiUnboundHostMsg`) — an `FFI` atom's host is not among the declaration's bindings (`externBindings`). A declaration with no `bind` clause is bound `c` under its Medaka name; a `js` binding is always written. Located at `edLoc` | `T-FFI-UNBOUND-HOST` |
| extern binds a host its row does not name | `Foreign declaration 'f' binds the 'js' host, and its result row names only 'c'; a target of the 'js' host would call the binding under a row that does not say so: add 'FFI "js"' to the row, or remove the 'bind js' line` (`ffiUnnamedHostMsg`) — a written `bind` clause names a host no `FFI` atom of the declaration's row names. Located at the clause. Not reported beside an unbound or missing host of the same row | `T-FFI-UNNAMED-HOST` |
| extern binds a host twice | `Foreign declaration 'f' binds the 'c' host more than once; keep one 'bind c' line` (`ffiDuplicateHostMsg`) — two `bind` clauses name one host. Located at the second clause | `T-FFI-DUPLICATE-HOST` |
| extern binds an unknown host | `Foreign declaration 'f' binds the unknown host 'rust'; a binding names 'c' or 'js'` (`ffiUnknownHostMsg`) — a `bind` clause names a host other than `c` or `js`. Located at the clause | `T-FFI-UNKNOWN-HOST` |
| extern C symbol not an identifier | `Foreign declaration 'f' binds the C symbol '2fast', which is not a C identifier …` (`ffiCSymbolMsg`) — a `c` binding, written or implied by the Medaka name (`f'` has no C spelling), is not `[A-Za-z_][A-Za-z0-9_]*`. Lexical only: a C keyword is not refused. Located at the binding | `T-FFI-C-SYMBOL` |
| extern JavaScript name not an identifier | `Foreign declaration 'f' binds the JavaScript name 'fetch-text', which is not a JavaScript identifier …` (`ffiJsNameMsg`) — a `js` binding is not `[A-Za-z_$][A-Za-z0-9_$]*`. Lexical only: a reserved word is not refused. Located at the clause | `T-FFI-JS-NAME` |
| under-determined effect var | `Under-determined effect variable <e> in method 'm' of interface 'I': …` — an interface method with a free effect tail var in RETURN position but no argument position (#784 Option A; dispatch could launder the effect) | `T-EFFECT-UNDETERMINED` |
| effect launder (impl body) | `Effect laundering in impl of 'm' for interface 'I': the body performs <X>, …` — an impl method body performing an INTRINSIC effect (not sourced from any argument) that is absorbed into a declared effect var and laundered to pure at the call site (#803; distinct from `T-EFFECT-UNDETERMINED`, which is signature-shape, and `T-EFFECT-LEAK`, which is a concrete/pure declared row) | `T-EFFECT-LAUNDER` |
| effect arg-occurrence uncovered | `Argument-only effect variable <e> in method 'm' of interface 'I': …` / `Effect variable <e> … carries <X> at an argument position, but a method row carrying <e> does not include it …` / `Effect variable <e> in function 'f' carries <X> at an argument position, but a row carrying <e> does not include it …` — the dual of `T-EFFECT-UNDETERMINED`: an effect var's ARGUMENT occurrences are rows an impl (or caller) can perform by using that argument, so a var appearing in no non-argument row (argument-only), or carrying argument-side atoms some non-argument occurrence lacks (uncovered), is rejected at the declaration (adversarial break 4 of #816; must be declaration-time — the same-tail row-unification arm loses the atom). ⚠️ **TWO SCOPES, NOT ONE.** The ARGUMENT-ONLY arm stays interface-method-only (`Some iface`, `argOnlyEffVarMsg`) — a direct top-level call is rejected at the CALL SITE instead (an ordinary effect-escape diagnostic), so widening this arm to plain functions would only false-reject honest inspectors of a row-kinded value. The UNCOVERED-ATOMS arm (#1103, slice 1/D-1) is NOT method-only: `checkArgEffVarCoverage` also runs over plain `DTypeSig` top-level signatures with an empty graded scope (`checkUndeterminedRetEffVarsDecl`, `iface = None`), because the same-tail row-unification hazard survives an ordinary top-level arrow just as readily as a method (`launderArrow : (Unit -> <Stdout \| e> Unit) -> (Unit -> <e> Unit)`); that arm's message names `in function 'f'` (`argAtomsUncoveredFnMsg`) rather than `in method 'm' of interface 'I'` | `T-EFFECT-ARG-UNCOVERED` |
| effect param variance mismatch | `Effect row mismatch inside a non-covariant type argument: <X> vs <Y>. This type parameter is used contravariantly, or behind a mutable cell, so the two rows must be EQUAL — weakening one to the other would let an effectful value be reached through a type that no longer mentions its effects. Write the same effect row on both sides. If the value here performs FEWER effects than the slot permits, that narrowing is safe but is still rejected, because unification is symmetric here and cannot tell which side is the declaration; eta-expand the mismatched function to recover — write `(s => f s)` in place of `f`, and when that function is nested inside a wrapper value here, rebuild the wrapper around the eta-expanded function (e.g. `Ref (s => f s)`). A value that performs MORE effects than the slot permits is rejected either way, so this recovery cannot widen a row.` (`paramVarianceMismatchMsg`) — D-2 (#1119, slice 4): `paramVarianceGuard` unifies the two argument types at a type-CONSTRUCTOR application (`TApp`) with `DynCtx.dcNonCovariant` set, so the arrow-row unifier's CLOSED~CLOSED arm (`closedRowEqCheck`, since #2557 an equality check everywhere) reports every closed~closed arrow-row pair whose atoms differ with this wording, when that type parameter's computed POLARITY (`dataParamPolarityRef`, per-parameter — contravariant, invariant, or a mutable-cell seed for `Ref`/`Array`) is not plain covariant. Closes the #1098/#1121 launder family (write-channel and contravariant-domain widening): before this code, `substMonoP`'s `TApp` arm propagated the SAME `pos` unchanged into every nested type argument regardless of the constructor's own variance, so a value whose type carried an effect row could be silently widened through a non-covariant parameter (a `Ref`'s stored function, a function-typed field's domain) and the row would be laundered away at the point the caller reads it back. Distinct from `T-EFFECT-INDEX-MISMATCH` (an `Effect`-kinded index argument, INVARIANT by kind, not by a computed data-parameter polarity) and from `T-EFFECT-LEAK` (an arrow's own latent row meeting a bound, not a nested type argument). Does not cover higher-kinded type-constructor heads or type aliases (#2107, #2108) — `dataParamPolarityRef` is seeded from ordinary first-order `data` declarations' constructor fields only. **The safe direction at a FRESH value is accepted (#2109):** a signed clause's body is inferred RESULT-FIRST against the signature (`inferExpected`), so `handler = Ref noop` at `Ref (String -> <Stdout> Unit)` meets the declaration while `Ref`'s slot is still a metavariable, the guard abstains, and `noop` is then checked against the DECLARED field type by the ordinary arrow-row rule. The order changes nothing for an already-typed value: `alias = idr box` (the #1098 laundering) pins `idr`'s result first and then meets `box`'s closed row as closed~closed, rejected as before. What remains rejected is therefore exactly the alias of an existing cell, in either direction; the eta-expansion recovery the message names is still valid for the cases the result-first order does not reach (an unsigned binding, a lambda-argument head). The result-first order is made sound by `unifyInto`: every argument flows into its pinned domain DIRECTIONALLY, so `Ref loud` at `Ref (Int -> <> Int)` is `T-EFFECT-LEAK`, not accepted | `T-EFFECT-PARAM-VARIANCE` |
| effect index eager | `Impl of 'gmap' for interface 'GMap' performs the effect variable <e> at call time, but the method's signature charges <e> only in a result INDEX (`f e …`), which promises the effect when the value is later forced, not now. …` (`indexEagerMsg`) — D-3 (#1095): under a GRADED signature whose only non-argument occurrences of an argument-carried effect variable are result INDICES (`gmap : (a -> <e> b) -> f e a -> f e b`), an impl that APPLIES its `<e>`-callback (or FORCES an `<e>`-indexed argument) performs `<e>` on an arrow the signature declares pure, which closes the rigid `e := <>` — the caller's effectful callback then runs from a call typed pure, with `check` green on both engines. Detected post-unify in `checkImplEffVarRigidity` (`checkIndexOnlyEffVarsOpen`): an INDEX-ONLY variable (`indexOnlyEffVars`) whose cell normalizes CLOSED. Scoped to index-only variables on purpose — a variable the method's own arrow charges (`map : … -> <e> f b`) may still close (the compiler's own `impl Mappable Parser` does; #825's channel, pinned, out of scope). Distinct from `T-EFFECT-ARG-UNCOVERED` (declaration shape — which a result index legitimately DISCHARGES; Val's #1095 comment shows removing that discharge reverts #822) and from `T-EFFECT-LAUNDER` (a concrete atom poured into the variable; here no atom is involved, the variable is CLOSED) | `T-EFFECT-INDEX-EAGER` |
| impl pins method-scheme var | `Impl of 'm' for interface 'I' pins the method's quantified type variable(s) 'b' …` / `… identifies quantified type variables …` / `… identifies effect variables …` — an impl (or specialized default) method body constrains a caller-owned quantified variable of the method scheme: pins a type var to a constructed type, identifies two of them (or one with an impl-head var), or identifies two effect vars (W3 method-scheme fidelity, DICT-SEMANTICS §3; #814).  The effect-atom half of the same check (an atom poured into a method effect var at an occurrence whose declared row lacks it) reuses `T-EFFECT-LAUNDER`. Since #823 the former #817 carve-out is gone: a method effect variable identified with an INSTANCE-HEAD row parameter (`impl Mappable (Async e)` storing the callback under the head's `<e>`) is also this code (`aliasesHeadRowMsg`) — implement the `Deferred*` family for an effect-indexed constructor instead. Also ``Impl of 'size' for interface 'Sizer' fixes the instance-head type variable(s) 'c', … Narrow the head to `impl Sizer (P String d)` …`` (`narrowsImplHeadMsg`): an impl body that fixes an instance-head variable to a constructed type or identifies two of them, so it holds only for the narrower head it names (W3-inst, DICT-SEMANTICS §3; #819) A body that fixes a variable of the impl's head, a type or an effect row, is this code too (`narrowsImplHeadMsg`). Both are located where the body first fixes the variable (`dcPins`), else at the body. | `T-IMPL-TOO-SPECIFIC` |
| impl missing requires | ``Impl of 'show2' for interface 'Show2' requires 'Show2' on the instance-head type variable 'a', but the impl does not declare that prerequisite. Add `requires Show2 a` to the impl.`` (`undeclaredImplPrerequisiteMsg`; `undeclaredImplPredicateMsg` when the residual has several arguments or a structured one, e.g. `requires Pick a Int Int`) — a predicate an impl body leaves on its head's variables that the impl's `requires` (with superinterfaces), the method's `=>` context and the head itself do not entail, located at the goal's site (W3-inst, DICT-SEMANTICS §3; #2721, #563 for `Num`) | `T-IMPL-MISSING-REQUIRES` |
| impl does not entail its super instance's context | `` `impl Sub (Box a)` must provide its superinterface `Sup (Box a)`, whose instance requires `Show2 a`, which the impl does not declare; add `requires Show2 a` to the impl `` (`superContextUndeclaredMsg`) — the same code and the same remedy as the row above, reached from the declaration rule W-super (DICT-SEMANTICS §3, #3995): for each direct super `D` of the impl's interface, the context of the instance `D` selects at the impl head (head variables rigid) must be entailed by the impl's `requires` with their superinterfaces. A residual over the head's variables is reported **at the impl declaration** (the interface name in its head; for a derived impl, the `data` or `newtype` declaration whose `deriving` produced it, with the remedy to write the impl by hand), whether or not any use reduces the goal. A residual that mentions a variable the head does not bind is left to the goal's use. Enforced by `checkImplSuperContexts`, beside `checkSuperImpls` | `T-IMPL-MISSING-REQUIRES` |
| super instance's context has no impl | `` `impl Sub (Box Bool)` must provide its superinterface `Sup (Box Bool)`, whose instance requires `Show2 Bool`, and no impl provides it; add `impl Show2 Bool` `` (`superContextNoImplMsg`) — W-super on a ground residual: the context of the super instance the impl head selects reduces to a ground goal no instance matches. No `requires` can supply it, so the remedy is the instance. Located at the impl declaration (#3995), or at the declaration a derived impl comes from | `T-NO-IMPL` |
| graded instance head kind | ``Instance head has the wrong kind for interface 'GThenable': the interface's type parameter is graded — kind `Row -> Type -> Type` — but `Box` has kind `Type -> Type -> Type` …`` / ``… but this head already applies 1 argument(s) to `Async`, leaving kind `Type -> Type` …`` — an `impl` of an interface whose type parameter is indexed by a row (`f : Row -> Type -> Type`, GRADED; EFFECTS-SEMANTICS §6, #822) or by an authority (`f : Authority FileRead -> Type -> Type`, §6.4) whose head does not carry a parameter of that kind at the interface's index slot, or which fixes the row by applying the family (`impl I (Async e)`). Soundness, not polish: the method type's `Row` slot elaborates to a `TEff` row while the constructor's own scheme has a plain tyvar there, and `unify` binds the two silently — the impl would be accepted with a grade that means nothing. Deliberately ABSTAINS when the head's kind is not knowable (a type alias — already policed by `T-ALIAS-ARITY` — or a head absent from the kind table, which includes an abstractly-exported row-indexed type, #804) | `T-IMPL-KIND-MISMATCH` |
| written type kind | ``` `Option` expects 1 type argument, got 0 …``` — a type written in a signature, annotation, field, alias, `requires` clause or impl argument whose constructor is under-applied (`Option` for `Option a`), over-applied (`Option Int Int`), or given an argument of the wrong kind (`Int String`); reported once per ill-kinded written type, at the written type (the `(,)` sugar included). What the refused type stands for is unknown, so no goal or mismatch over it is reported, in the module or an importer. The impl-head peer for GRADED slots keeps `T-IMPL-KIND-MISMATCH` | `T-WRITTEN-KIND-MISMATCH` |
| non-recursive value let | `'x' is not in scope on the RHS of its own binding …` (`:4923`) | `T-NONREC-VALUE-LET` |
| cyclic local value | ``` `a` evaluates itself while it is bound, through `a -> g -> a`; …``` (`localCyclicValueMsg`) — language-design I3 over a `where` group (`types/tc_init.mdk`, `localCycles`), located at the value's right-hand side; the path is the shortest one back to the value whose first hop is a read | `T-NONREC-VALUE-LET` |
| local binding not constraint-polymorphic — **RETIRED; NEVER EMITTED BY THE CURRENT BINARY** | `local binding 'h' is used at two different types (…), but it cannot be polymorphic: …` — rejected a `let`/`where` binding that forwarded a constrained callee's dictionary and was used at two types, because local bindings could not take dictionary parameters (#866 / #1021, #1986). Retired by dictionary-abstracted local bindings (#1082): such a binding generalizes and each use is applied to the dictionary solved at that use, so the program is accepted with each use reaching its own instance. Row kept so a reader who meets the code in an old log can find it | `T-LOCAL-CONSTRAINED-MONO` |
| do not a monad | `do requires a monad` | `T-DO-NOT-MONAD` |
| `<-` bind outside do | `bindOutsideDoMsg` — `<-` in a bare (non-`do`) block | `T-BIND-OUTSIDE-DO` |
| discarded statement value | `this statement's value (<Type>) is silently discarded — only a Unit-typed expression may stand alone as a statement` (`discardedValueMsg`) — a non-final, non-`let` bare-block statement (`DoStmt.DoExpr`) whose inferred type does not unify with `Unit` (`checkStmtNotDiscarded`). A free/unconstrained result var is pinned to `Unit` via plain `unify` and never reaches this code — only a CONCRETE non-`Unit` type does. The exception is an index assignment `c[k] := v`, whose container may be one that is changed in place: with the type of `c` unknown it is held and judged when the type is known or at the module's end (`settleIndexDiscards`), and one that stays unknown is this code, with a `help` asking for an annotation. Carries a `help` naming the fix (`let _ = …`) and, when the statement's own span is recoverable (`exprLoc`), a machine `fix` inserting it; `exprLoc` returns `None` for a bare unparenthesized application (the common case — the outer `EApp` carries no `ELoc`), so `fix` is frequently absent and the location is the lexical one (`ModuleCtx.mcLoc`: the span of the innermost enclosing construct) rather than the statement's own start. Distinct from routing through bare `unify`, which would render the generic `Type mismatch: Int vs Unit` (ERROR-QUALITY.md dims 3/5: doesn't name the rule or offer the fix) | `T-DISCARDED-VALUE` |
| cyclic superinterface | `cyclic superinterface: …` | `T-CYCLIC-SUPERINTERFACE` |
| cyclic top-level value | ``top-level value `total` evaluates itself while it is initialised, through `total -> impl Gives Box -> total`; …`` (`cyclicValueMsg`) — language-design I3: a non-`main` top-level value whose initialiser evaluates (an application head or argument, a scrutinee, a `let` right-hand side, an operand) a member of its own recursive group in the module's initialisation graph (`types/tc_init.mdk`), or stores a value member of it (a direct constructor, tuple, list or record component, or an argument of an under-saturated local call), located at the binding. A stored component is read at initialisation; a stored function or impl is not run. The path is the shortest one back to the value whose first hop is such a read. The static form of the runtime `E-CYCLIC-VALUE`, which an admitted program no longer reaches | `T-CYCLIC-VALUE` |
| conflicting impl | `conflicting \`impl X\`: defined in … and …`; also `overlapping impls of X (defined in … and …): neither … nor … is more specific than the other, and neither module imports the other, …` (`cohUnrelatedMsg`): an incomparable pair in two modules that do not import each other (DICT-SEMANTICS §8 I5.4) | `T-CONFLICTING-IMPL` |
| incomplete impl | `'impl Iface Ty' is missing method 'm'. …` — an impl omits an interface method that has no default body (P0-17) | `T-INCOMPLETE-IMPL` |
| `requires` chain does not shrink | ``cannot resolve this constraint: following the `requires` clauses of the matching impls still needed `Tag (Wrap (Wrap … Int))` after 32 steps that did not make the goal smaller, the limit; …`` (`requiresDepthMsg`) — a walk through instance contexts spent its fuel under DICT §3 W2's one measure (`reqWalkEnter`): a step to a strictly smaller goal vector is free, any other step spends one unit of `requiresNonShrinkingFuel` (32). Reported by every solving walk through `reqWalkReported` — `residualPredsOf` (a generalizing binder), `goalResiduals` (a goal of a body with a written context, and an impl body's goal on a head variable, W3-inst), `checkNestedReqs` (the end-of-body obligation checker's nested `requires`) and `nestedRequireGoals` (a boundary's prerequisites) — at the goal's site, on every verb. Only a context that keeps growing its goal without repeating one reaches it (`impl Tag (Wrap a) requires Tag (Wrap (Wrap a))`, issue 2120, which used to overflow the compiler's stack); a shrinking chain resolves at any depth, so a given 40 steps down is reached (issue 3802, formerly a false reject here under a flat 32-step bound). **A resource limit reported as a reject, never silent**: continuing would drop the predicate from the binding's inferred context and its `λd̄.` prefix (issue 1562). The goal rendered is the one reached when the fuel ran out, which the message says. Distinct from `T-REQUIRES-CYCLE` (the walk repeated a goal) and `T-NO-IMPL` ("no instance matches") | `T-REQUIRES-DEPTH` |
| `requires` chain repeats a goal | ``cannot resolve this constraint: the `requires` of `impl C (Box a)` asks for `C (Box a)`, which this chain of `requires` is already resolving, so it never ends; …`` (`requiresCycleMsg`) — a walk through instance contexts reached a goal equal to one already on its path (same interface declaration, pointwise-identical arguments), DICT §3 W2. Reported by the same solving walks and the same `reqWalkReported` as `T-REQUIRES-DEPTH`, at the goal's site, on every verb. The message names the impl whose `requires` posed the repeat — the one the selector picks for the parent goal — and the repeated goal. Reached by a self-naming context, from a call (`g x = cm (Box x)` with `impl C (Box a) requires C (Box a)`, issue 1575) or from another impl's body (issue 3801); both used to abort the compiler with `E-STACK-OVERFLOW` after ~40 s, unlocated, because the end-of-body obligation checker followed `requires` with no bound. Distinct from `T-REQUIRES-DEPTH` (no goal repeats, the goal keeps growing) | `T-REQUIRES-CYCLE` |
| `requires` evidence cannot be routed — **RETIRED; NEVER EMITTED BY THE CURRENT BINARY** | the existence test and the evidence reader (`findMatchingImplReqsU`) read one module-scoped impl environment, so a goal some impl matches always yields that impl's `requires` (#5324) | `T-REQUIRES-UNROUTED` |
| method route word is not unique — 🚨 **RETIRED (unreachable) SINCE ARCH B-2.1-g; NEVER EMITTED BY THE CURRENT BINARY** | ``Cannot route the call to `tagOf` at `Wrap Int`: two or more impls that define `tagOf` share this receiver's head type constructor, and they are declared in modules that this one does not import …`` (`routeWordAmbiguousMsg`) — ONE guard, `reportRouteWordSkew`, on both bare-word arms of `keyForSite` (the non-colliding `Some` arm and the `None` arm, whose callers answer it with the same bare goal-head tag). 🚨 **RETIRED AS THIS ROW'S OWN LAST SENTENCE PRESCRIBED**: ARCH B-2.1-g repointed `keyForSite` onto the graph-global `perRun.bodyImplEnvRef` (`perRun` since replaced by `ModuleCtx` as a parameter) (selection through `ieSelectRowByMethod`, collision retest through `ieHeadCollidesByMethod`), so the prefix count and the graph count this guard compared **are one count** and the disagreement it reports cannot arise. `keyForSite` no longer calls it. 🚨 **AND THE CODE IS NOW GONE: `ARCH B-2.1-d` DELETED `routeWordHeadSkew`/`reportRouteWordSkew`/`routeWordAmbiguousMsg`**, together with the whole prefix-table read side they were inseparable from (`headCollides` → `countHead` → `bucketOfHead` — thirteen bindings in one argued sweep, with the two write-only refs `shadowKeyTableRef`/`universeKeyBucketsRef`). The deletion was argued, not incidental: `B-2.1-g` had already made the guard unreachable, and the class it covered — a bare route word naming two impls — is now handled correctly rather than rejected, because the word is taken graph-globally. **Row kept rather than removed so a reader who meets the code in an old log can find it; it is NOT a code the current binary can emit, and the guard no longer exists.** ⚠️ It never covered issue 1578 — that shape is named in `T-REQUIRES-UNROUTED`'s row and stayed REPRO with this guard live. What replaced it is not another diagnostic but the absence of the defect: the route word now names the impl the checker selected, on every import order. The rest of this row is the historical record of WHY the word had to move, and is worth keeping accurate: **A DELIBERATE FALSE-REJECT WIDENING, and it is louder-not-quieter on purpose** (ARCH B-2.1-f, Stage B sprint). `B-2.1-b2` moved the three SELECTION legs onto the graph-global `IE` and left the method-keyed ROUTE WORD on the topological prefix table by design (AM-1: repointing it renames route words and re-mints the seed). Its own `nearest miss:` Item 4 recorded the residual as a *naming* skew; **MEASURED, it is a MISCOMPILE** — with `impl Tag (Wrap a) requires Tag a` plus the more specific `impl Tag (Wrap Int)` in a module the goal's own does not import, `check` exited **0** (human *and* `--json`), `build` exited 0, and the built binary exited **139**, because the site emitted `call @mdk_impl_Tag__Wrap_a___tagOf(i64 %t2)` — an **arity-2 define called with ONE argument**, the value cell landing in the dict slot. The guard fires exactly on the disagreement that produces it: the prefix table says the head is UNIQUE (so a bare word is stamped) while the whole graph says two or more impls defining that method share it (so the emitter resolves that word by declaration order, to a different impl). ⚠️ **ONE DIRECTION ONLY** — 0-vs-1, 1-vs-1, 2-vs-2, 2-vs-3 are all untouched, which is what keeps #1564/#1599/#1072 drained; a prefix that already collides stamps a canonical key, which names one impl on any substrate. ⚠️ Distinct from `T-REQUIRES-UNROUTED` (an impl matched and its `requires` could not be recovered) and from `W-INCOMPARABLE-IMPLS` (the impls genuinely have no min⊑ — here they do, and the checker even selects it correctly; only the emitted WORD is ambiguous). ⚠️ Deliberately **not** `requiresUnroutedMsg`'s string: the impl min⊑ actually selects here carries no `requires` and needs no dictionary, so *"Cannot pass a dictionary for …"* would misname its own cause. **It retires WITH the route-word repoint** (#1113 / ARCH B-2.1-g), which is when the two counts become one. Located through `sxSite`, exactly as `T-REQUIRES-UNROUTED` is | `T-ROUTE-WORD-AMBIGUOUS` |
| unlocated elaboration residual (`run --json` only) | ``type error in <target>, detected during elaboration (the run/build type pass); no located diagnostic is available for it, and `medaka check` may not report this program at all — see issue #1812`` (`genericResidualDiag`, `compiler/tools/run_cmd.mdk`) — the JSON twin of the human arm's `residualOrGeneric` generic deflection. It exists so that `run --json` can never exit 1 with both streams empty: `residualFiles` is reached because the elaboration gate armed, and its `[]` clause (a residual list that carries no entry to attribute) must still emit a document. Attributed to the ENTRY file, which is also where a `pathMap` miss lands, so the `file` field is always a real path. ⚠️ **NO KNOWN INPUT REACHES IT**, and two reviewers failed to construct one: the two files the drain's T4 census names as its whole population both take `run`'s ACCEPT path. So it is verified by reading, not by running, and it is untested by construction. ⚠️ `test/diag_census.sh` is structurally blind to it — the census enumerates codes observed FIRING in the fixture corpus, so a code nothing reaches is neither counted nor flagged as undocumented; this row, not the census, is what puts it in the inventory | `T-RESIDUAL` |
| entry exceeds the target profile (`check`/`run`) | `` `main` performs <Net> via `main → lookup`, and the target `wasmgc/node` does not grant Net `` (`refusalDiag`, `compiler/tools/target_check.mdk`); an entry file with no `main` of its own gets ``no `main` entry found, so there is nothing to check against the target `P`; add `main = ...` `` (`missingEntryDiag`). The target check of `docs/design/TARGETS-DESIGN.md` §5: with a profile selected (`--target`, else the manifest's `[target] profile`), `check`, and `medaka test`, the language server and `medaka mcp` for a file that declares a `main` (`compiler/tools/target_gate.mdk`), refuse a typechecked program whose entry invocation summary (`invocationSummary` over `main`'s scheme, the `check-policy` analysis) is not subsumed by the profile's grants (`types.capability_policy.manifestAllowed`); the `via` route is `effectRoute`'s (`compiler/tools/check_policy.mdk`), which follows the program's own modules and stops at the first standard-library function, as `check-policy`'s "reached via" does; `run` always checks, against `eval/run` narrowed by the selected profile (`runProfile`). Only builtin host labels and `FFI` are gated; a module-declared label is admitted whatever its spelling. `IO` is admitted exactly when the selected profile's `IO` join (`ioJoinGrants`) is non-empty: on `wasmgc/wasi-p2`, whose join is empty, an `IO` atom is refused ("does not grant any host label"). Under a profile with a non-empty join the typechecker already bounds every `IO` by that join, so a declared `<IO>` entry that performs a withheld label is the effect-leak error at the site that performs it, not this one. Located at `main`'s signature, else its definition, else line 1 of the entry file. Not reached without a selected profile on `check`; on `run`, a `main` that `mainEntryError` refuses keeps that refusal. Pinned by `test/target_fixtures_test.mdk` | `T-TARGET-CAPABILITY` |
| reached extern not bound for the target's host (`check`/`run`/`build`) | `` the extern `cAdd` is reached via `main → cAdd`, and has no binding for the host `js`, which the target `wasmgc/node` calls foreign code through (it binds `c`); add a `bind js` clause or build for a target whose host it binds `` (`noBindingDiag`, `compiler/tools/target_check.mdk`); under `eval/run` the tail reads ``the target `eval/run` calls foreign code through no host (it binds `c`); build for a target whose host it binds``. Every profile with a host grants `FFI`, so the foreign-call wall is the binding (`docs/design/TARGETS-DESIGN.md` §7). With a profile selected, every user extern (not a `stdlib/runtime.mdk` catalog name) that the program reaches (`ir.dce.reachedExternChains`: `dceFilter`'s reach over the whole elaborated program, so an impl method, an interface default, a top-level let group or a value-position reference all reach) and that has no binding (`externBindings`) for the profile's host (`profileBindingHost`: `c` on llvm, `js` on wasmgc, none on `eval/run`) is refused, one diagnostic per declaration, located at the declaration in its own module's file, with the chain of names that reaches it. When any declaration is refused, `T-TARGET-CAPABILITY` is not reported: on `eval/run`, the one profile that withholds `FFI`, both would name the same foreign call. Pinned by `test/target_fixtures_test.mdk` | `T-TARGET-NO-BINDING` |
| reached built-in not provided by the target (`check`/`run`) | ``the built-in `renameLink` is reached via `main → renameLink`, and the target `wasmgc/node` does not provide it (BUG: the wasm host moves no link: its `rename` refuses one and it has no `renameLink`): this is a gap in the compiler, not in the program``; a built-in `medaka run` leaves out on purpose (`deliberateRefusal`: a `PERMANENT` cell of the interpreter's column that the native one lowers) reads ``the built-in `netResolve` is reached via `main → lookup → netResolve`, and `medaka run` refuses it on purpose (sockets work only in a built program)``, with the `medaka build` command as its help (`builtinRefusals`, `compiler/tools/target_check.mdk`). Every profile selects a column of the extern catalog (`core_validate.profileColumn`; `eval/run` reads the interpreter's). A runtime extern, or a module's redeclaration of a catalog name, that the program reaches (`ir.dce.reachedExternRoutes`: on an emitter's column everything it lowers, every impl among it; on the interpreter's what it evaluates, an impl only once a reached call names its method) and whose row is `NotProvided` on that column (`core_validate.unprovidedOn`) is refused, one diagnostic per built-in, with the row's gap kind choosing the cause phrase (`PERMANENT` "by design", `BUG` "a gap in the compiler, not in the program"; `WASM-GAP` and the other kinds read as their own). The advice follows (`gapAdvice`): on the interpreter's column, when an emitter provides the built-in, to build (naming `t` under `run --target t` when `t` provides it); on an emitter's, "choose a target that provides it" when another emitter does and the gap is not `BUG`. Located at the definition of the last user step on the route (the entry's `main` when the route is the built-in alone). When the capability rule (`T-TARGET-CAPABILITY`) also refuses, that refusal wins and this one is not reported. A built-in that is only imported or shadowed by a local binder is not reached. Pinned by `test/target_fixtures_test.mdk` and, per (profile, row) pair, `compiler/tools/target_check_test.mdk` | `T-TARGET-NOT-PROVIDED` |
| entry exceeds the policy of the run (`run --policy`) | `` `main` performs <Exec "curl"> via `main → sync → fetch`, which the policy `policy.toml` does not grant; the policy grants Exec "echo" `` (`policyDiag`, `compiler/tools/target_check.mdk`). `medaka run --policy <file>` reads the file's `[agent.capabilities]` (`compiler/tools/run_policy.mdk`) and compares it with the manifest of the entry's `main` (`types.capability_policy.manifestAllowed`, the comparison `check-policy` makes), after the target's capability rule and before any built-in rule or evaluation. The tail says what the policy does grant for the refused labels, or that it has no entry for them; a `main` that performs `IO` is told to write the labels in its place. The help line gives, for each refused label other than `IO`, the line `medaka manifest` prints for it, which is the line that grants it (`grantHelp`); it says so when the key already has values to keep, and when `true` is the only value that covers the effect. Located at the entry's `main`. A policy that admits the entry lets the VM start the built-ins the catalog holds for a policy (`policyHeld`: `runCommand`, `runCommandBatch`), which `T-TARGET-NOT-PROVIDED` refuses without one and on the tree evaluator. A file that cannot be read or applied stops the run with an uncoded `error: the policy …` line. Pinned by the `policy_*` cases of `test/target_fixtures_test.mdk` | `T-RUN-POLICY` |
| empty record update | `empty record update` | `T-EMPTY-RECORD-UPDATE` |
| unsupported (internal) | `typecheck: unsupported expression/pattern/operator …` | `T-UNSUPPORTED` |
| unknown module ordinal (internal) | `internal error: this module was checked with an unknown module ordinal …` (`ordinalSentinelMsg`) — `checkBodyImpl` (at its entry, before any module-keyed read) or `runFinalChecks` (at its tail; the two collapse to one report) was handed `declEnvsOrdOf`'s miss sentinel (`0 - 1`). **Unreachable from its callers** (every driver passes a module id over the very list `buildDeclEnvs` indexed, and the core pass's `""`) and the guard exists so a new driver cannot arrive silently: at `-1` all four members — `checkCoherence` (`cohRowsOwnedBy`), `checkInterfaceCycles`/`checkPhantomMethods` (`ceRowsVisibleAt`/`ceRowsOwnedBy`) and `checkSuperImpls` (`ceLookupAt` for the supers) — abstain and the whole tail degrades to a silent accept. `declEnvsOrdOf`'s own header prescribes exactly this remedy: abstain loudly at the READER, never a sentinel that means "everything". ⚠️ It cannot see a valid-but-WRONG ordinal, and `globalCoherenceConflict` takes no ordinal at all (SA-6, sprint repair round) | `T-INTERNAL-ORDINAL` |
| authority obligation left undecided at the module's end (internal) | `internal error: an authority obligation was left undecided when the module closed …` (`rootUnsettledMsg`) — `checkBodyImpl`, after `settleRoot` | `T-INTERNAL-ROOT` |
| stamped body breaks a scope invariant (internal) | `internal error: the stamped reference … names binder …` / `… held by a local binder in scope but was left unstamped` / `… stamped as a top-level name but a local binder in scope holds it` / `two binders of one scope … share binder …` (`refFaultMessage`, `frontend/resolved_check.mdk`) — a `Local` naming a binder that is not the innermost of its spelling in scope, a `Global` stamp or an `EVar` on a name a local binder holds, or two binders of one scope sharing a `BinderId` | `T-INTERNAL-STAMP` |
| **non-exhaustive match** (warning) | `non-exhaustive match — some values may not be covered` (`:4644`) | `W-NONEXHAUSTIVE` |
| **unreachable match arm** (warning) | `unreachable match arm — this pattern is already covered by an earlier arm` | `W-UNREACHABLE-ARM` |
| **`⊑`-incomparable impls** (warning) | `Overlapping impls of C: <h1> and <h2> are not ordered by specificity — neither head is more specific than the other, so a goal matching both has no most-specific impl to pick` (F-3d) | `W-INCOMPARABLE-IMPLS` |

**Distinct-kind totals:** deliberately NOT written down — see the TL;DR bullet for the
one-line `grep` that derives them. The counts that stood here (and the divergent ones in
the TL;DR, which this note tried to reconcile) were both stale: the reconciliation was
itself evidence that a hand-maintained count in a doc is a liability, not a fact. The
table above is the inventory; the grep is the census.

---

## 2. Code taxonomy

Per-stage prefixes: **`L-`** lex, **`P-`** parse, **`R-`** resolve, **`T-`** type,
**`W-`** warning. `kind` (the JSON `kind` field) is **derived** from the prefix:
`L→lex`, `P→parse`, `R→resolve`, `T→type`, `W→warning`. Names are stable/greppable
kebab-case; never renumber (append only).

### Lex
| Code | Kind |
|---|---|
| `L-UNTERMINATED-STRING` | unterminated string literal |
| `L-QUOTE-AFTER-BLOCK` | A `"` directly after the closing `"""` of a `"""` or `r"""` block. A block ends at its first `"""`, so the fourth quote would open a second literal and the error would land wherever that literal stopped; it is refused at the quote instead. The help says how to end a block's text with a quote (`\"` in a plain block; `r#"…"#` in place of a raw one) |
| `L-RAW-ENDS-EARLY` | A hashed raw string that ended before its writer meant it to, because its text holds a `"` followed by its count of `#`. What follows is then read as code, and the first error of that is far from the cause, so the report is made at the literal's closing `"#` in place of that error, lexical or grammatical. It is made when a later `"#` has no opening of its own, is not in a comment, and leaves the source lexing with no error once the string runs on to it, and one sign more is there: the string's text holds an `r#"` of its own count, as a quoted literal's does (the first such string is reported); or, for the last hashed string before the first lex error, its line goes on past it with something other than a closing bracket or a comma, or the later `"#` is followed by the end of its line, a closing bracket or a comma. The message gives the line the string opens on and the line of the `"#` that ends nothing, and says to write the text with one more `#`. A plain string left open that begins with `#` keeps `L-UNTERMINATED-STRING` |
| `L-UNTERMINATED-COMMENT` | unterminated block comment |
| `L-BAD-ESCAPE` | invalid escape sequence, or `\"` in code, where a string was to begin |
| `L-BAD-UNICODE-ESCAPE` | Any `\u{…}` escape the lexer must reject. Two families: **ill-formed** — the digit run is empty, is not closed by `}`, or contains a `_` (a digit separator in *integer* literals, deliberately not here — #592); and **well-formed but naming no character** — out of range (`> 10FFFF`), or a UTF-16 surrogate (`D800`–`DFFF`), which is never a scalar value. **The enumeration of causes lives in the guard clauses of `uniEscWellFormed`/`uniEscTermErr`/`uniEscErr` (`compiler/frontend/lex_literal.mdk`), not in this cell** — read them there. This row used to say "Covers **both**… the two messages", which #592 silently made wrong by adding four more; a list written down here has no derivation and no expiry, so it is stated as a rule instead: *every* `\u{…}` defect shares this one code (as `L-INT-OVERFLOW` does across its two stages) because they are one user-facing defect — "this escape is not a character" — and *every* message therefore opens with the `"unicode escape"` prefix that `parseErrCode` (`compiler/driver/diagnostics.mdk`) keys on, while still naming its specific cause in prose. Three checks are independently load-bearing and none is redundant: shape (an ill-formed run has no codepoint to check at all, and its terminator is not where the scanner assumed — the #592 S0), digit count (`parseHex` accumulates in a wrapping 63-bit `Int`, so `\u{8000000000000041}` = 2^63+65 once wrapped to `65` and lexed as `A`, which no range check can see), and range (which no digit count can see — `\u{110000}` is 6 digits). Raised from all five `\u{…}` scan sites (char literal, plain/triple string, both interpolation continuations) |
| `L-BARE-UNICODE-ESCAPE` | (#515) A `\u` immediately followed by a hex digit rather than `{` — the fixed-width `\uXXXX` spelling other languages use, which Medaka does not accept (Medaka's is `\u{…}`, braced — see `L-BAD-UNICODE-ESCAPE` just above). **Distinct from that code on purpose**: `L-BAD-UNICODE-ESCAPE` is for a `\u{…}` the lexer already opened but had to reject; here no brace was ever written, so there is nothing to diagnose about the escape's content, only its spelling. Before this code existed, a bare `\uXXXX` fell through to the generic `L-BAD-ESCAPE` ("invalid escape sequence '\u'"), which never mentioned that a unicode escape exists under a different spelling — the discoverability gap an agent hit when it hand-built a 621-case test battery from raw char codes instead of `\u{...}` literals rather than discover the accepted spelling. The message embeds both spellings as its first two backtick-quoted words (`` `\uXXXX` `` then `` `\u{XXXX}` ``), reusing the malformed-radix/malformed-float `twoBacktickWords`/`oldNewFixOf` machinery (`compiler/driver/diagnostics.mdk`) for a machine `fix` — a literal brace-wrap of exactly the hex digits written, whatever the run length. Raised from both sites that dispatch on an escape letter that isn't `\u{` (`literalEscape`, `charEscape`; `compiler/frontend/lex_literal.mdk`) |
| `L-BAD-CHAR-LITERAL` | A character literal that is not exactly one codepoint (#668). Three causes, one code because they are one user-facing defect — "a `Char` is exactly one codepoint": **empty** (`''`), **multi-codepoint** (`'ab'`), and **unterminated** (`'a`<EOF>, or a valid escape not immediately followed by a closing quote — `'\na'`, and equally a valid `\u{…}` escape not immediately closed, `'\u{41}z` / `'\u{41}ab'`). All three messages open with the `"character literal"` prefix that `parseErrCode` (`compiler/driver/diagnostics.mdk`) keys on; the enumeration lives in the guard clauses of `charRead`/`charEscape` (`compiler/frontend/lex_literal.mdk`), not this cell. A **bad escape** inside a char (`'\v'`) is NOT this code — it shares `L-BAD-ESCAPE` with the string path via the same `"invalid escape sequence '\x'"` message and the shared `commonEscDecode` table, because "this is not a valid escape" is the same defect in both literal kinds. A valid multi-BYTE single codepoint (`'é'`, `'😀'`) is one codepoint and is accepted — the check counts codepoints (source array elements), never bytes |
| `L-BAD-BYTE-LITERAL` | A byte literal `b'x'` (character notation for a `U8`) whose body is empty, has more than one character, or carries a bad escape, or is unterminated. A `b'` starts a literal only before a backslash or one character closed by `'` (see SYNTAX.md); other primed names stay identifiers. The escape set is the char-literal set (`commonEscDecode`, `\u{...}`) plus `\xNN` with exactly two hex digits (`\x100`, `\x1`, `\xZZ` are refused). Raised by `readByteLiteral` (`compiler/frontend/lex_literal.mdk`) |
| `L-BYTE-NON-ASCII` | A byte literal whose decoded character is above `\x7F` (`b'é'`). The message and help list the character's UTF-8 bytes as `b'\xNN'` literals (`b'\xC3'`, `b'\xA9'`); no machine fix, because the replacement is a list of literals, not one |
| `L-BYTE-LITERAL-IDENT` | An identifier spelled like a byte literal, `b'a'`, which lexes as a byte literal now. Detected where the lexer can see a binder: right after `let`/`rec`/`mut`, at column 0 (a top-level binder), or glued to a following identifier character (a letter, digit, `_` or `'`). The help text asks for a rename of every occurrence (`b_a`); there is deliberately no machine fix, because a fix at the binder alone leaves the use sites as byte literals and changes the program's value |
| `L-BAD-CHAR` | unexpected character |
| `L-HS-LAMBDA` | stray `\` (Haskell lambda `\x -> e`; suggest `x => e`) |
| `L-HS-DOLLAR` | stray `$` (Haskell low-precedence apply; suggest direct apply/parens/`\|>`) |
| `L-BLOCKCOMMENT` | `/* … */` C-style block comment (suggest `{- … -}` block / `--` line) |
| `L-SEMICOLON` | trailing `;` statement terminator (suggest newline/indentation separation) |
| `L-INT-OVERFLOW` | an integer literal that does not fit its type. The **lexer** rejects a magnitude of 2^64 or more (`integer literal too large for U64 (max 2^64 - 1)`); a magnitude from `2^62 + 1` up to `2^64 - 1` is a *wide literal*, which only a `U64` holds (`docs/design/INTEGER-TYPES-DESIGN.md` §3.2 item 4). The lexer admits exactly `2^62` as an `Int` literal (it sees only unsigned digits — the `-` is a separate token) so that the writable minimum `-2^62` survives. The **parser** raises it for a negated wide literal and for a wide literal (or a positive `2^62`) in PATTERN position, and keeps `kind: "lex"` for these. The **typechecker** raises it once a literal's type has grounded: a literal outside a fixed-width type's range (`integer literal 300 does not fit U8 (0..255)`, `checkFixedWidthLiterals`, `compiler/types/tc_literal_ranges.mdk`, literal patterns included), a negative literal at `U64`, and a wide literal at any type other than `U64` — `Int` included, which is where the pre-wide-literal lexer cap used to reject it (`integer literal 0xFFFFFFFFFFFFFFFF does not fit Int`, `checkWideLiterals`). All stages share one code because they are one user-facing defect, and every message opens with the `"integer literal"` prefix; the lexer and parser messages keep the `"integer literal too large"` prefix that `parseErrCode` (`compiler/driver/diagnostics.mdk`) keys on. The typechecker-raised ones carry the code directly and report `kind: "lex"` like the other two |
| `L-FLOAT-OVERFLOW` | float literal whose magnitude overflows the IEEE-754 double range (e.g. `2e308`) and would parse to `inf` — rejected at the source so it never reaches codegen as an invalid `store double inf` |
| `L-MALFORMED-FLOAT` | (#677) A `.` next to digits with no valid float on the other side. Three shapes, one code — each is "a float literal is malformed", not a separate defect: **leading** (`.5` — a `.` immediately followed by a digit is never valid Medaka; a member-access field name is an identifier, never a digit, so this can only be a float missing its integer part; caught in `singleOp`'s `.` case, skipped when the dot is glued to the end of another expression — `x.5`, `arr[0].5` — where `.5` is ambiguous enough that the pre-existing downstream diagnostic is left in place), **trailing** (`5.` — digits then `.` with nothing after it that could continue a legal-if-ill-typed postfix; caught in `numFinish`, so it only ever fires for a dot immediately following the digit run THAT CALL just scanned — never a dot after an older, already-tokenized literal, e.g. `5.0.toString` is untouched), and **exponent** (`5.e3` — digits, `.`, then something that reads as a decimal exponent; folded into the trailing shape because an `Int`/`Float` literal can never have a REAL field named `e3`, so reading it as the missing fractional digit is always correct). All three messages open with the `"malformed float literal"` prefix `parseErrCode` keys on and embed both the offending spelling and the suggested one in backticks (`` `5.e3` … `5.0e3` ``) so `parseErrHelpFix` can build a machine `fix` without re-deriving either from the diagnostic's single-point `Loc` |
| `L-MALFORMED-RADIX` | (#677) `0x`/`0b`/`0o` immediately followed by the digit separator `_` (`0x_FF`) — `_` is only legal BETWEEN digits (`0xD_EAD`), not right after the prefix. Caught in `scanNumber`, complementing `isRadixPrefix`'s existing "≥1 valid digit after the prefix" requirement. When the literal has digits after the bad `_` run, the message embeds both spellings in backticks (`` `0x_FF` … `0xFF` ``) for a machine `fix`; when it has none at all (`0x_`, `0x___`) there is no safe spelling to suggest, so the message carries only the one backtick pair and `fix` is `None` (`help` still is) |

### Parse
| Code | Kind |
|---|---|
| `P-PARSE` | general "expected …" parse failure (umbrella) |
| `P-UNEXPECTED-EOF` | unexpected end of input |
| `P-BAD-NEQ` | `!=` used for not-equal (suggest `/=`) |
| `P-HS-CASE` | Haskell `case … of` (suggest `match e` with `pattern => body` arms) |
| `P-OCAML-MATCH-WITH` | OCaml `match e with` (caret on the `with`; suggest `match e` with indented `pattern => body` arms). A `with` after `let rec` keeps its own removal message |
| `P-NO-POW-OPERATOR` | `**` exponentiation (caret on the first `*`; suggest `pow`). Two adjacent `*` tokens only; `* *` and `(*)` are untouched |
| `P-HS-OPERATOR` | a Haskell operator with another spelling in Medaka, named with what to write: `xs !! i` (`xs[i]`), `m >>= f` (`andThen m f`), `f <$> xs` (`map f xs`), `x ^ y` (`pow x y`). `!!` only after an atom, where a deref takes one atom; `a + !!r` is a deref of a deref |
| `P-HS-SIG` | Haskell `f :: T` type-signature syntax (`::` is cons; suggest `f : T`) |
| `P-BRACE-BLOCK` | C-style `{ … }` brace block on `if` (suggest `then`/`else` + indentation) |
| `P-FOR-WHILE` | foreign `for`/`while` loop (suggest recursion or list functions) |
| `P-DEF-KEYWORD` | foreign `def`/`function` header (suggest `f x = …`) |
| `P-GUARD-BAR-IN-MATCH` | `\|` used for a MATCH-ARM guard, which uses `if` (#591; caret on the `\|`, machine-applicable `fix`: replace `\|` with `if`) |
| `P-GUARD-IF-IN-EQUATION` | `if` used for an EQUATION (function-clause) guard, which uses `\|` (#591; caret on the `if`, machine-applicable `fix`: replace `if` with `\|`) |
| `P-RAW-STRING-AFTER-DOT` | a `.` immediately followed by a raw string literal, `p.r"x"`, which the lexer reads as the literal and not as the field `r` applied to a string (machine-applicable `fix`: a space between the `r` and the quote; the message also offers parenthesising the field access) |
| `P-RESERVED-KEYWORD` | a reserved keyword (`as`, `test`, `type`, …) used where a variable/pattern name is expected (machine-applicable `fix`: append `_`). Two producers, one code — deliberately, because it is one defect: `reservedIdentKeyword` fires wherever the grammar wanted a pattern, and (#935) the pre-scan (`BoundKeyword` in `parse_prescan.mdk`) fires for the five CONTEXTUAL keywords `let`/`rec`/`if`/`then`/`else` at a top-level binding LHS (`let = 5`, `if : Int`). Those five cannot go through `reservedIdentKeyword` — a fatal there would break match-arm guards and every `let rec` (see its comment) — so the position does the disambiguation instead. Both arms build the message with `reservedKeywordMsg`, which is what `isReservedKwMsg` keys on, so the code and the `append _` fix are shared rather than duplicated |
| `P-MISSING-WHERE` | (#1160) an `interface`/`impl` header with members indented below it but no `where`. One code for both headers because it is one defect. **Anchored at the header KEYWORD, not at the token the parser tripped over** — the header ends in a name, which `canEndExpr`, so the indented member line is absorbed as an application continuation (LAYOUT-SEMANTICS §7.1) and the parser over-consumes it as another type argument before failing one line late, on a `:`/`_` that is entirely correct. `help` only, no `fix`: the repair is an insertion at the end of the header LINE, a position not derivable from this diagnostic's single-point `Loc` |
| `P-DO-ENDS-IN-BINDING` | a `do` (or `defer`) block whose LAST statement is a `let` or an `x <- e` bind. A block's value is its last expression, so a trailing binding has nothing to yield; before this the program passed `check` and died at run time (`E-NONEXHAUSTIVE-MATCH`) or failed with an unrelated `Type mismatch`. Raised by the parser (`doBlockResult`) because statements carry no span of their own after parsing; anchored at the offending statement's first token. A plain (non-`do`) block ending in `let` stays valid and yields Unit. `help` only, no `fix`: the repair is an expression the parser cannot invent |
| `P-WHERE-BODY-SAME-LINE` | (#1140) an `interface`/`impl` member written on the same line as `where` (`interface Foo a where m : a -> String`). `where` heralds a block only as the LAST token of a line (LAYOUT-SEMANTICS §7.1, §9), so no block is opened and the member belongs to nothing; the parser used to return an EMPTY member list here and register a method-less interface with no diagnostic at all. Caret on the misplaced member. `help` only, no `fix`: the repair is a line break plus an indent, not a single-span edit |

### Resolve (one per `ResError` constructor)
| Code | Constructor |
|---|---|
| `R-UNBOUND` | `UnboundVariable` — also covers the sibling constructors `UnboundVariableIsField` (the name is a field of a record in scope), `UnboundVariableExported` (the name is exported by an already-imported module, or, through the driver's post-pass `withStdlibExports`, by stdlib modules the file does not import; suggests the selective import, naming every exporting module), `UnboundVariableIsModule` (#514: the name is itself an imported module's id, e.g. bare `import string` then a reference to `string`; a bare import binds no names, so this points at `import string.{…}`/`import string as M` instead of falling through to an unrelated edit-distance guess), and `UnboundQualifiedElsewhere` (#1287: an alias-qualified reference, `Alias.name`, whose bare suffix `name` resolves via the prelude or another module — but the alias's own module never bound it, because that module only supplies an `impl` for the method rather than defining or re-exporting it itself; e.g. `import vector as V` then `V.toList`, where `toList` is core's `Foldable` method and `vector` only has an `impl`. Names the actual rule instead of a bare `Unbound variable`, and does not claim a method can never be alias-qualified — `Alias.name` resolves fine whenever `name` IS bound in `Alias`'s own module, e.g. `import core as C` then `C.toList`. Fired ONLY when the bare suffix resolves via something outside the importing file — a bare suffix that instead resolves to the importing file's OWN top-level binding, or a local scope binder of the same name, is not "elsewhere" at all, so that case falls through to the plain `UnboundVariable` fallback instead) |
| `R-UNKNOWN-CTOR` | `UnknownConstructor` |
| `R-UNKNOWN-CTOR` | `TypeOnlyCtor` — a constructor occurrence (an expression, pattern or record-head occurrence) that nothing binds, whose type an import names without `(..)` (a plain member or a dotted name binds the type alone). The text names the type and the `import <module>.{<Type>(..)}` that binds its constructors, `<module>` being the module that declares the type, also when the import names a hub that carries it (MedakaLang/medaka#5478, MedakaLang/medaka#5573). It shares its code with `UnknownConstructor`: the verdict is the same, an unknown constructor, and only the remedy differs. |
| `R-UNKNOWN-CTOR` | `NewtypeCtorUnbound` — an expression, pattern or record-head occurrence of a `newtype`'s constructor spelled as the imported type (`W` after `import a.{W}`), which no import form binds. The occurrence-site peer of `R-NEWTYPE-CTOR-PRIVATE`, which reports the same fact at an import member: here the verdict is an unknown constructor, one error per occurrence, and the remedy tail is the shared `newtypeCtorRemedy` (an accessor function). |
| `R-UNKNOWN-CTOR` | `AbstractCtorUnbound` — an expression, pattern or record-head occurrence of a constructor of an abstract `data` type (`P` after `import a.{P}`), which its declaring module withholds. The peer of `NewtypeCtorUnbound` for `export data` without `public`: one error per occurrence, the remedy read from the type's declaration and naming the declaring module, also when the import names a hub that carries the type (MedakaLang/medaka#5573). |
| `R-UNKNOWN-TYPE` | `UnknownType` |
| `R-UNKNOWN-EFFECT` | `UnknownEffect` — special-cases the removed `Mut`/`Panic` labels with a migration hint (same code) |
| `R-AMBIGUOUS-EFFECT` | `AmbiguousEffect` — an effect label WRITTEN in a row that ≥2 non-`core` imports bring into scope under one spelling. The effect peer of `R-AMBIGUOUS-TYPE`: labels are identified by their declaring module (`EffLabel`, `compiler/types/effect_rows.mdk`, keyed `mod::Name`), so two modules' same-spelled `Audit` are distinct labels that a joined row keeps apart; the collision is only in the importing module's scope, and it is fired where the label is written, never on import alone. The module's own declaration settles the name. Located at the atom (`eatLoc`, the atom's own span since 2026-09-25), as are `R-UNKNOWN-EFFECT` and an atom's `R-UNBOUND-AUTHORITY`; a qualifier's `R-UNBOUND-AUTHORITY` (`String @p`) still falls back to the enclosing expression, since `TyQual` carries no span |
| `R-UNBOUND-AUTHORITY` | `UnboundAuthority` — an atom's parameter (`<FileRead p>`) or a qualifier (`String @p`) names an identifier that nothing to its LEFT in the same signature writes — neither a named arrow `(p : String) ->`, nor a bare name in a type argument (`Handle p`, which the typechecker reads as an authority binder when the slot's declared kind is `Authority L`) — and that is not an `Authority`-kinded parameter of the enclosing `data`/`newtype`/`type` head or an existential binder of the constructor. Binders are lexical: a local annotation cannot refer to the enclosing function's binder. Resolve checks only that the name was WRITTEN to the left; whether it is an authority or a type variable is `T-AUTHORITY-KIND`'s question |
| `R-UNBOUND-TYPE-VAR` | `UnboundSuperVariable` — an interface's `requires` clause names a type variable that is not one of the interface's parameters (`interface Sub a requires Sup b`). A dictionary of the interface carries one for each superinterface at the interface's own arguments (DICT-SEMANTICS §2), so the clause names no type the superinterface's dictionary could be built at. Located at the superinterface's name. `UnboundHeadVariable` — a `data`, `newtype` or `type` declaration uses a type variable its head does not declare (`data T = T a`), located at the declared name. `UnboundRequireVariable` — an `impl`'s `requires` clause names a variable its head does not (`impl Sub (B c) requires Sup b`), located at the required interface's name |
| `R-MISPLACED-AUTHORITY-BINDER` | `MisplacedAuthorityBinder` — a named parameter `(p : String)` written anywhere but immediately left of an arrow (as a tuple component, a type argument, a result). A `(p : Authority L)` group is not this: on a head it is a kinded parameter, leading a constructor's fields it is an existential binder |
| `R-MISPLACED-CONTEXT` | `MisplacedContext` — a context (`C a =>`) written where no declaration reads it: inside a type (after an arrow, as a type argument or a tuple component, inside a parenthesised result), in the right-hand side of a `type` alias, or on a constructor's or `newtype`'s field. A declaration reads the contexts at the start of a written type, through the effect rows and contexts before it (`sigConstraintsOf`, `compiler/types/tc_decls_types.mdk`); the elaborator dropped one anywhere else, so `type Sh a = A a => a -> String` with `f : Sh a` was told to add the `A a =>` it had written, and `data Box a = Box (A a => a)` held an unconstrained `a`. An `impl` head's own qualifier (`impl Zero (Eq x => Int)`) is not refused: a qualified head is the type under the qualifier (`docs/spec/DICT-SEMANTICS.md` §3); a context deeper in the head is. Three messages, one per place (`ppResError`): inside a type (``the `A` context is written inside a type, where it constrains nothing; a context goes at the start of a signature, before the whole type``), in an alias, on a field. Located at the context's first interface name. Produced by the one walk of written types (`checkTypeGo`, `compiler/frontend/resolve.mdk`), which carries the place a context at the node it stands on would be lost in, and none while it is still at the start. No machine-applicable `fix`: where the context belongs depends on which signatures use the type |
| `R-UNKNOWN-FIELD` | `UnknownField` |
| `R-FIELD-NOT-IN-RECORD` | `FieldNotInRecord` |
| `R-DUPLICATE-DEF` | `DuplicateDefinition` |
| `R-UNKNOWN-INTERFACE` | `UnknownInterface` |
| `R-CANNOT-DERIVE` | a `deriving (…)` name no deriver claims (#421). Emitted by `checkDerives` (`compiler/frontend/desugar.mdk`), pushed by the driver, so it accumulates like every other diagnostic. Distinct from `R-UNKNOWN-INTERFACE` on purpose: `deriving (Num)` names a REAL interface that simply has no deriver, so the message reports what was observed ("cannot derive 'Num' for 'Dist'; supported: …") rather than concluding the name is unknown. The supported list is `map fst` of the same deriver table the lookup uses, and `data` and `newtype` have separate tables — a newtype cannot derive `Generic` here, so it is not advertised on one |
| `R-METHOD-NOT-IN-INTERFACE` | `MethodNotInInterface` |
| `R-EXTERN-WITH-BODY` | `ExternWithBody` |
| `R-PRIVATE-NAME` | `PrivateNameAccess` — carries a did-you-mean over the names the module does export (same policy as `UnboundVariable`), which populates `help`/`fix`. `UnexportedName` when the module declares the name without `export`, and `PreludeNameImport` when the prelude binds it, so the import is not needed: neither carries a did-you-mean |
| `R-NO-EXPORTED-CTORS` | `NoExportedConstructors` — a `T(..)` import member naming a type with no constructors to bring. The remedy is read from the type's declaration (`typeDeclOf`, `compiler/frontend/visibility.mdk`: its declaring module and kind), not from the surface of the module the import names: a `type` alias has no constructors (remove `(..)`), an abstract `data` names the declaring module, a public `data` a hub carries without `(..)` names the hub's `export import` (MedakaLang/medaka#5544), and one whose constructors the hub's own hide (`SettledConstructors`, SHADOW-SEMANTICS L10(a)) names the declaring module's import. |
| `R-PRIVILEGED-REEXPORT` | `PrivilegedReexport` — a test sibling (`foo_test.mdk` beside `foo.mdk`, `docs/design/TEST-SIBLING-ACCESS-DESIGN.md` §3.3) writes `export import foo.{…}` or `export import foo.*` and the hop would carry a name `foo` does not export: a private value, type, interface or effect label, or a constructor `foo` withholds. The sibling may import such a name; re-exporting it would hand it on (Rust's E0364/E0365). One error per offending member, located at the member; a wildcard or single-name path is located at its `import`. The sibling's own exports never carry the name either way: they are built from the subject's exported view. |
| `R-NEWTYPE-CTOR-PRIVATE` | `NewtypeCtorNotExported` — an import member (`T(..)` or the ctor named directly) tries to bring in a `newtype`'s constructor (#1311). Deliberately a separate code from `R-NO-EXPORTED-CTORS`: that code's type is exported *abstractly* and its message ends "export with `public export`", which is a real remedy there — but a `newtype`'s constructor is unconditionally module-private (`public newtype` is a parse error; there is no spelling that exports it), so the same advice would be actively wrong. Before this code existed, resolve accepted the member silently and the failure surfaced two stages later as a bare `T-UNBOUND: Unbound variable: <ctor>` at the *use* site, with no mention of the import. A `.*` wildcard import stays silent (as it already is for an abstractly-exported `data`'s ctors) since there is no import member to locate a refusal on. A bare member that is an exported *type* name is a type import, not a ctor request, even when a `newtype`'s ctor shares that spelling (`import bytes.{Bytes}` for `newtype Bytes = Bytes ByteBlock`, #3205): the type binds, the same-spelled ctor stays out of scope, and no code fires. |
| `R-BARE-CTOR-IMPORT` | `BareCtorImport` — a selective member list names a `data` constructor directly (`import m.{Red}`) rather than its type (#3314). Ruled a reject, never a warning: the fix is `T(..)` to bring the type's constructors in as a set, or an aliased `Alias.Ctor` reference — both stay accepted. A self-named type/ctor (`data Foo = Foo`) is unaffected: the plain member still binds the TYPE, same reasoning as `R-NEWTYPE-CTOR-PRIVATE`'s self-named-type carve-out (#3205), extended here from newtypes to ordinary data. Through a module whose own type of the same name hides the constructor's type (SHADOW-SEMANTICS L10(a)), the message names the declaring module's import. |
| `R-ABSTRACT-CTOR-IMPORT` | `AbstractCtorImport` — a selective member list names a constructor directly (`import m.{A}`) of a `data` type that `m` exports abstractly (#3752). Names the constructor, its type and the remedy (`public export data` where the type is defined), matching the `R-NO-EXPORTED-CTORS` message for the `X(..)` form. A constructor `m` does not have at all still reports "no exported name"; the hint does not cross an `export import` hop. |
| `R-ABSTRACT-FIELD` | **RETIRED; NEVER EMITTED BY THE CURRENT BINARY**. Was `AbstractFieldAccess`, a record-head field on a type exported abstractly. A record head is a constructor occurrence and its fields are judged against the constructor it binds: a field that constructor lacks is `R-UNKNOWN-FIELD` (`R-FIELD-NOT-IN-RECORD` when another record owns the field), and a head over a type exported abstractly binds no constructor (`R-UNKNOWN-CTOR`) |
| `R-UNKNOWN-MODULE` | `UnknownModule` |
| `R-AS-PATTERN-MISPLACED` | `AsPatternMisplaced` |
| `R-OR-PATTERN-BINDERS` | `OrPatternBinders` — every alternative of an or-pattern must bind the same names. When an alternative is a bare lowercase identifier (`n \| otherwise => ...`), the message adds the steer that a match-arm guard uses `if`, not `\|` |
| `R-OR-PATTERN-MISPLACED` | `OrPatternMisplaced` |
| `T-OR-PATTERN-BINDER-TYPES` | every alternative of an or-pattern must bind each name at one type; the message names both alternatives and their types |
| `T-OR-PATTERN-TOO-MANY` | the product of the or-pattern alternatives in one arm, clause or binding pattern may not exceed 256; the message names the count and the limit and suggests nested matches |
| `T-ORPHAN-IMPL` | ``impl of `Display` for `List Bool` is an orphan: this module declares neither the interface nor a type in the head. …`` — an impl may be declared only in the module of its interface or of a type constructor written anywhere in its head; the prelude's builtin types belong to the prelude, except the sized integers (`u8`, `u16`, `u32`, `u64`, `i32`, `i64`) and `Array` (`array`). Located at the interface token; the remedy names the modules that may declare it (`orphanImplMsg`) |
| `R-NONREC-VALUE-LET` | `NonRecursiveValueLet` |
| `R-DUPLICATE-BINDING` | `DuplicateBinding` |
| `R-DUP-BINDING` | `DuplicateValueBinding` — a second definition of a name that takes no parameters, next to the first or not |
| `R-CLAUSE-ARITY` | `ClauseArityMismatch` — the clauses of one function (top-level, `let`/`where` local, impl method, interface default) must all take the same number of parameters (Haskell 2010 4.4.3.1). Names the function and both counts (the group's first clause and the first differing one) and is located at the differing clause. A group containing a nullary clause is `R-DUP-BINDING`'s, not this code's. |
| `R-DUPLICATE-REEXPORT` | `DuplicateReexport` — two members of one module's `export import` lists write one name for two declarations, in the value, type, constructor, interface or effect-label namespace (`docs/spec/SHADOW-SEMANTICS.md` L10(a)). Located at the later member; the text names both modules. A wildcard re-export writes no name, and one declaration by two paths is one |
| `R-DUPLICATE-SIGNATURE` | `DuplicateSignature` — a top-level name carries >=2 of its own type signatures (unambiguous: a legitimate multi-clause function has exactly one). S-2 fix (2026-07-13); for a name this check covers, it replaces `R-DUPLICATE-BINDING`'s "must be contiguous, merge them" advice — that advice is wrong when the two runs are genuinely unrelated definitions, not one function split by accident. |
| `R-DUP-BINDER` | `DuplicateBinder` (non-linear pattern / repeated parameter / a constructor's existential binder spelled like the head's `Authority` parameter or repeated in its own list, `duplicateCtorBinders` / a field a record constructor declares twice / a type parameter a head declares twice) |
| `R-AMBIGUOUS-OCCURRENCE` | `AmbiguousOccurrence` — the help's selective-import fix (#3218) reads `import <mod>.{n as <alias>}`, not `import <mod>.{n}`: a plain selective import of the same bare spelling still collides with a wildcard import of the other module, since the bare name stays doubly-bound; renaming on import is the spelling that actually clears the collision. Where a member alias bound the name, the message gives each declaration's own name and imports it by that. Also fired at an alias-qualified occurrence `A.n` whose alias surfaces bind `n` to two or more distinct declarations (SHADOW-SEMANTICS L10), located at the occurrence; `T-AMBIGUOUS-REEXPORT` still reports the value-only case at the import until resolve runs on every path (MedakaLang/medaka#5263). A key with a method among its declarations has no typechecker code of its own: where resolve does not run (the native `test` and doctest builds), the typechecker reports a written occurrence of such a key under this code, at the occurrence (`reportAmbiguousAliasUse`), so the verdict, code and location agree with resolve's. The help names the module that declares each declaration, and says when that module's own surface binds a second declaration of the name (L10(a)), since no import of it then names its own alone. |
| `R-AMBIGUOUS-CTOR` | `AmbiguousConstructor` — a bare constructor USED (pattern or expression) under which explicit non-`core` imports bring ≥2 DISTINCT constructor declarations into scope (#674). Keyed by declaration, not by module (#3720): one declaration reached through two paths (a direct import beside an `export import`, or two re-exporters) is one candidate and is not ambiguous. The constructor peer of `R-AMBIGUOUS-OCCURRENCE`. Fired at the USE site (importing both but never using the ctor stays legal). A module alias separates two constructors, so the help offers `import <mod> as <alias>` then `<alias>.T`, as the ambiguous-type error does. |
| `R-ORPHAN-SIGNATURE` | `OrphanSignature` — a top-level type signature whose name no clause, `let rec` member or `extern` in the same module binds (#3848). Located at the signature's name token (`DTypeSig`'s site), as `R-DUPLICATE-SIGNATURE` is. When a same-module binding without a signature is within the did-you-mean edit distance, the message names it, since a misspelling in either name leaves one orphan on each side, and the JSON `help`/`fix` carry it as every did-you-mean does: the fix renames the signature to the binding. Interface and impl member signatures sit inside their declarations and are never checked here. |
| `R-DEFAULT-WITHOUT-SIGNATURE` | `DefaultWithoutSignature` — an interface member has a default body and no signature in the interface (`helloI x = "Hello " ++ nameI x` with no `helloI : a -> String`). The parser gives a default clause the placeholder type `_`, and with no signature to replace it the typechecker reported the placeholder: an impl and a default that "pin the type variable `_`", a method that "does not mention interface parameter `a`", and an ambiguous instance at the call (#1460). Refused in resolve instead, once per member, at the member's name: ``interface `GreetI` gives `helloI` a default body but no signature; an interface declares the type of each member: add `helloI : <type>` above the default``. A resolve error, so the typechecker does not run on the module. No machine-applicable `fix`: the type is the author's to write |
| `R-AMBIGUOUS-TYPE` | `AmbiguousType` — a TYPE name WRITTEN (in a signature/annotation, a record-pattern head, or a record-literal head) that ≥2 non-`core` imports bring into scope under one spelling (#1110 Stage A-1). The type peer of `R-AMBIGUOUS-OCCURRENCE`, with the identical trigger: a SCOPE collision, i.e. ≥2 DISTINCT type declarations visible in one module under one spelling. Keyed by declaration, not by module (#3720): the same declaration reached by two import paths is one candidate. It says nothing about two modules that each declare the name and are never imported together — those never meet in one scope (that is A-2's registry re-keying, not a use-site diagnostic). Fired at the USE site: importing both and never naming the type stays legal, and the using module's OWN declaration settles the name rather than participating. `import m as A` binds `m`'s TYPES as `A.Name` same as it does values (#2412), so unlike the constructor/interface peers, qualifying with a module alias genuinely resolves the collision — the help names that fix, alongside dropping the name from one import list. |
| `R-AMBIGUOUS-INTERFACE` | `AmbiguousInterface` — the interface peer, at all four interface-occurrence positions (a `=>` predicate, a superinterface, an impl `requires`, and the interface an `impl` is OF). Separate from `R-AMBIGUOUS-TYPE` because types and interfaces are separate namespaces (one file may declare both `data Foo` and `interface Foo a` and check clean), so the two ambiguity sets are computed from disjoint export lists and are never keyed together. ⚠️ Its span is best-effort: none of the four occurrence carriers holds a `Loc`, so it is located from the `Ty`s beside the head, then the enclosing expression, then (for a `=>` predicate) the constrained type's own first span. Two shapes have no span anywhere in the AST and report unlocated — a superinterface (`Super` has no `Ty` position at all) and a predicate whose types are all variables in a signature whose body is too. Both are pre-existing and shared with the `R-UNKNOWN-INTERFACE` at the same sites. |
| `R-INTERNAL-EXTERN` | `InternalExternAccess` |
| `R-IMMUTABLE-ASSIGN` | `ReassignImmutable` — bare reassignment `x = e` of an existing binding (beta immutability model; use `Ref` + `:=`). Note: `let mut` is rejected earlier, at the parser (a `P-*` parse error), not here. |
| `R-DUPLICATE-IFACE-METHOD` | `DuplicateInterfaceMethod` — two `interface`s among **one module's own declarations** declare the same **method** name (Stage B / Phase 4b "Q1"). Rejected **on the declaration**, not at an ambiguous occurrence, so the ambiguity is unrepresentable rather than merely unreported. ⚠️ **This NARROWS acceptance:** two interfaces sharing a method name whose impls sit at *disjoint* receivers compiled and ran correctly before, and is rejected now — the help text says so rather than implying the program was always illegal. **Scope, by construction of the site** (`duplicateErrors` ← `buildErrors`, which has no import table): the prelude is **not** consulted, so a collision with a prelude standalone stays the `W-PRELUDE-METHOD-SHADOW` case ruled by `docs/spec/SHADOW-SEMANTICS.md` S1-PRELUDE / [#1499](https://github.com/MedakaLang/medaka/issues/1499), and a collision with a prelude *interface method* is left exactly as it behaves today — pinned as [#1672](https://github.com/MedakaLang/medaka/issues/1672) (`test/must_fail_fixtures/1672-prelude-iface-debug-collision/`), a member of [#1182](https://github.com/MedakaLang/medaka/issues/1182)'s family (bare-name-keyed candidate merge ranked by receiver type — same mechanism, prelude as one participant): on the pinned cell `check`/`run`/the built binary all silently agree on the *prelude's* impl, but selection is receiver-TYPE-directed, not a rule that always resolves to the prelude — see #1672's body for the measured reachability set (wildcard/qualified/re-export/no-import cells, other colliding prelude methods, and a signature-variant cell where `run` and the built binary disagree instead); imports never enter, so two interfaces in **different** modules — the residual [#1182](https://github.com/MedakaLang/medaka/issues/1182)/[#1620](https://github.com/MedakaLang/medaka/issues/1620) class — are **not** covered and stay live. **Span-less by construction, not by omission:** `DInterface` carries no `Loc` (`declLoc` sends it to `None`). `IfaceMethod` itself gained a fourth field (`Option Loc`) in the `prelude-shadow-agreement` sprint (see the `W-PRELUDE-METHOD-SHADOW` row below) so a method name's own span now DOES survive to resolve where that field is populated — this diagnostic simply does not consume it: `duplicateErrors` reports at the interface DECLARATION (via `DInterface`'s absent `Loc`), not at the individual method, so `IfaceMethod`'s span is available but unused here, not itself absent. A repeated method name *within one* interface is deliberately **not** reported here (a different, still-unchecked shape). |
| `R-MODULE-LOAD` | Not a `ResError` constructor — a driver/loader-level failure (missing/cyclic import, unreadable module) surfaced by `medaka check`/`run`/`build`'s multi-module load step, bucketed under `R-*` like the rest of this table since it has no lex/parse/type home. Span-less (`loc = None`) unless the failing import's own `import` line could be recovered. |
| `R-PACKAGE-MANIFEST` | Not a `ResError` constructor — a loader-level refusal of the load's packages (`driver/package_graph.mdk`): one dependency name at two directories, a name that is also a module or directory it would shadow, a declared directory that does not exist, a key that is not the `[package] name` of the package it names (`KeyNotName`; the fault stands alone at its line, with no shadowing fault beside it), a directory that holds no package (`NamesNoPackage`: no `medaka.toml`, a manifest with no `[package] name`, or the stdlib's own directory). Both new causes depend on the entry that judged the graph (the entry manifest's line for the key replaces the line, and a replaced line is not judged). Located at the manifest line (`file` is the manifest, not the checked target; with several faults, the first one's line, and the message carries them all). Separate from `R-MODULE-LOAD` so that a caller keying off `code` can tell a manifest to edit from an `import` to edit; the undeclared package and the package without the module stay `R-MODULE-LOAD`, located at the import. Carried as `LoadPackages`. |
| `R-FILE-NOT-FOUND` | Not a `ResError` constructor — the CLI target path itself could not be read (`check --json`/`build --json`'s `readFile` on the entry fails before any loading starts). Span-less. Exists so a caller keying off `code` can tell "the file doesn't exist" apart from `R-MODULE-LOAD` ("an *import* doesn't resolve") — see `cjSourceReadJson`, `compiler/driver/cli_diagnostics.mdk`. |
| `R-FILE-NOT-UTF8` | Not a `ResError` constructor — the CLI target path exists and is readable, but its bytes are not valid UTF-8, so it is not Medaka source (`check --json`/`build --json`'s entry read, through `readSourceE` in `compiler/driver/source_read.mdk`). Span-less. Separate from `R-FILE-NOT-FOUND` because the remedy differs: re-encoding the file, not fixing the path. The plain CLI and an imported module report the same message (`sourceNotUtf8Message`); an import still surfaces as `R-MODULE-LOAD`. See `cjSourceReadJson`, `compiler/driver/cli_diagnostics.mdk`. |
| `R-TEST-MODULE-IMPORT` | Not a `ResError` constructor — a loader-level refusal: a module whose file name does not end in `_test.mdk` imports one whose resolved file name does (entry, dependency or `<stdin>` as importer). `_test` files may import `_test` files. Located at the offending `import`, carried as `LoadTestImport` like `LoadCycle`. The check reads the resolved file name, never the module id text. |
| `R-BUILD-FAILED` | Not a `ResError` constructor — `medaka build --json`'s (#1078) envelope for a failure at the EMIT/CLANG stage, i.e. AFTER the front-end gate (the emitter child's, writing the envelope `check --json` prints) has already reported clean. Carries the emitter/linker's own message verbatim as `message`; span-less. A note of the same build (`W-KEEP-IR-FAILED`) is a diagnostic after it, not part of its message. Distinguishes "the emitted program is fine, the backend choked" from every front-end `R-*`/`T-*`/`P-*`/`L-*` code the same envelope can also carry on that command. See `cjBuildFailedJson`, `compiler/tools/build_verb.mdk`. |

### Type — see the §1 typecheck table (`T-TYPE-MISMATCH`, `T-NO-IMPL`,
`T-MISSING-CONSTRAINT`, `T-AMBIGUOUS-INSTANCE`,
`T-AMBIGUOUS-METHOD`,
`T-UNROUTED-DISPATCH`,
`T-INFINITE-TYPE`,
`T-UNKNOWN-FIELD`, `T-MISSING-FIELD`, …).

### Warnings
| Code | Source |
|---|---|
| `W-AUTHORITY-WHOLE-LABEL` | a text authority read as a whole path or program label, or a text with a `..` that widened a pattern-ranging binder (typecheck `matchWarnings`; `settleWholeLabelReads`) |
| `W-NONEXHAUSTIVE` | non-exhaustive `match` (typecheck `matchWarnings`) |
| `W-UNREACHABLE-ALT` | an alternative of an or-pattern arm already covered by an earlier unguarded arm or, in an unguarded arm, an earlier alternative of the same arm (typecheck `matchWarnings`; `checkMatchRedundant`). Reported only when the arm as a whole is reachable; top-level alternatives only |
| `W-UNREACHABLE-ARM` | unreachable/redundant `match` arm — pattern already covered by an earlier unguarded arm (typecheck `matchWarnings`; `checkMatchRedundant`) |
| `W-UNREACHABLE-CLAUSE` | unreachable function clause — the earlier clauses whose guards cannot fall through already cover it (exhaust `unreachableClauses`) |
| `W-GUARD-INEXHAUSTIVE` | guards may not be exhaustive (exhaust) |
| `W-NONEXHAUSTIVE-CLAUSES` | non-exhaustive clauses of a multi-clause function — a constructor is not covered by any clause (exhaust; the function-clause analog of `W-NONEXHAUSTIVE`) |
| `W-INCOMPARABLE-IMPLS` | two overlapping `impl`s of one interface whose heads are `⊑`-**incomparable** — neither is more specific than the other (typecheck `matchWarnings`; `checkCoherence` → `cohClassify`). DICT-SEMANTICS §6.1 choice-point 2 condition **(a)**, which that clause licenses as *"at most a warning at declaration time … but acceptance is per-goal"*; the acceptance decision belongs to the goal-site `min⊑` reject (`T-AMBIGUOUS-INSTANCE`). ⚠️ **Not the whole of the old `T-CONFLICTING-IMPL`.** Two *mutually*-`⊑` (α-equal) heads still take that ERROR code: they satisfy (a) but violate §6 C1 outright (two `⊑`-minimal elements), and `entryCovers` makes equal heads cover each other, so the goal-site reject never sees them. An incomparable pair in two modules that do not import each other takes that ERROR code too (DICT-SEMANTICS §8 I5.4): no module's goal site has both impls in scope unless a third imports both. A pair is not reported when an impl at the two heads' common instance is in scope wherever both are |
| `W-OPEN-GOAL-COMMITTED` — **RETIRED; NEVER EMITTED BY THE CURRENT BINARY** | Was a warning at a non-closed goal whose candidates had no `⊑`-minimum, where the checker committed to the first-declared match. Retired by DICT-SEMANTICS §6.2 T4's open-goal rule (R-SC3): such a goal is now `T-AMBIGUOUS-INSTANCE` at the goal. Row kept so a reader who meets the code in an old log can find it |
| `W-MAIN-SHAPE` | `main` is a FUNCTION (`main () = …` / `main x = …`; arity check on the raw decl, no type info needed). Every verb forces a zero-arg `main` and none applies one; a zero-arg VALUE `main` of a non-Unit type is printed through `Display` and is not diagnosed (#2413). Severity is per verb: a warning on `check` (`driver.diagnostics` `mainArityWarning`/`mainShapeWarnings`), an error on `run` and `build`, which refuse to start (`mainEntryError`), as the playground's pre-emit guard does. Located on the body's first span; routed through the ordinary `Diag` envelope on every verb × form cell (#1236) |
| `W-MAIN-MISSING` | the entry module has no `main`. An error on `run`, `build` and the playground, rendered `error: <file>: no 'main' found …` (no position to point at); never reported by `check`, since a library module has none (`mainEntryError`) |
| `W-KEEP-IR-FAILED` | Not a typecheck warning — `medaka build`'s best-effort `--keep-ir` copy could not be written (the build itself succeeded; the copy is diagnostic evidence, never a build input, so failing it must not fail the build). Span-less: it reports on an output path, not on source. Authored at `keepIrOutcome` (`compiler/driver/kept_ir.mdk`) as a `Diag` on the build report rather than as text appended to the status line, which is what lets `build --json` carry it at all — before [#2243](https://github.com/MedakaLang/medaka/issues/2243) that channel printed the front-end gate's envelope verbatim and dropped every build-stage note. The plain CLI renders it as `warning: <msg>` via `ppBuildReport`, deliberately NOT through `ppDiagCliLines`, whose unlocated arm would prepend `<unknown location>` (#2400 F3) to wording that has never carried it. |
| `W-PRELUDE-METHOD-SHADOW` | An interface method declared in module `M` whose name collides with an **implicit-prelude standalone**, which the declaration therefore makes unreachable by its bare name anywhere in `M`. Required by `docs/spec/SHADOW-SEMANTICS.md` **S1-PRELUDE (b)** (ruled 2026-08-10, [#1375](https://github.com/MedakaLang/medaka/issues/1375) item 2) and implemented by [#1499](https://github.com/MedakaLang/medaka/issues/1499): under (a) the interface method wins the name and the program is well-defined and **accepted**, so the collision is **observable** but is **not** an error — an error would narrow acceptance on working programs. Emitted from `preludeStandaloneShadows` (`compiler/frontend/marker.mdk`, the inverse direction of Phase 78b's `shadowRename`, sited beside it so both directions are auditable as a set) and wired at the **two** sites `checkGuardExhaustivenessWith` occupies in `compiler/driver/diagnostics.mdk` — `analyzeFrom` (flat) and `foldModuleTc` (per module) — via `preludeShadowWarnToDiag`. No table and therefore no key: a pure function of two decl lists, evaluated per (module, prelude) pair and consumed immediately. Located on the method NAME's own span, carried by `IfaceMethod`'s fourth field (`Option Loc`, added by this work; see the `R-DUPLICATE-IFACE-METHOD` row above, whose span-less-by-construction note predates it). Visible on all four verbs: `check` (human), `check --json`/MCP/LSP, `run` and `build`, a library's module included, because the code is one of `compositionWarnCodes` (`compiler/driver/diag_report.mdk`). **No machine-applicable `fix`:** a `Fix` is a single-span replacement and the repair (renaming the method) is multi-site — an agent applying a one-span fix verbatim would rewrite the declaration and leave every call site broken. The help names the shim recovery only. ⚠️ **The negative list has SHRUNK TO ONE, and the help has not moved with it** — re-measured 2026-09-20 on both arms of `#95`, in the colliding shape, all three verbs plus the executed binary: `import core as C` → `C.N` now **binds**, `check` exits 0 and the built binary is correct, so it is no worse than the shim this help already names (both fail under `run` on the one pre-existing `#1497` defect, which is the evaluator's bare-name global method cell and not the spelling's). `import core.{n as pn}` also binds but **does not recover** — a rename resolves to the ORIGIN bare name, which is the name the interface method has taken. `export import core.{n}` + module alias is the one that stays on the list: still an S0, though its 2026-08-10 **SIGSEGV is gone** (the binary now exits 1 with `E-DISPATCH-NO-IMPL`) and it is **not drained**. Naming the module alias in the help is a deliberate deferral, not an oversight: the recovery it would name is only correct on `check` and `build` until `#1497` is fixed, and a help text that names a repair whose `run` arm dies is a `[W-QUIETER]` trade, not a win. The measured list lives in `SHADOW-SEMANTICS.md`'s recovery table |

#### Adding a typecheck-stage warning

A warning is a full diagnostic, so it gets a code the same way an error does:
**authored at the push site, never inferred downstream.** Concretely:

1. Push a `TcDiag <code> 2 <loc> <msg> <help> None` onto **`matchWarnings`**
   (`ModuleCells`, `compiler/types/tc_types.mdk`). Despite the name that channel is the general
   typecheck-warning channel, not a match-specific one. `<msg>` keeps the leading
   `"Warning: "` — the text renderers print it verbatim and only
   `diagOfTypeWarning` strips it.
2. Add the code to the table above.

**The `W-` prefix is load-bearing, not a naming convention.** The JSON `kind` is
derived from the code's prefix (`codeKind`), so the code you author decides how
every consumer classifies the diagnostic. A demoted error that keeps its `T-*` code
reads as a type *error* to anything filtering the per-stage taxonomy. `diagKind`
(`compiler/driver/diagnostic_value.mdk`) stops that from rendering incoherently — a
`SevWarning` diagnostic can never emit a per-stage kind — but it deliberately does
**not** rewrite your code: inventing `W-FOO` from `T-FOO` would be the same
derive-identity-from-spelling mistake in the other direction. Author a new `W-*`
code; do not reuse the error's.

⚠️ `diagKind`'s rule is *"a warning may not render a per-STAGE kind"*, **not**
*"severity 2 implies kind `warning`"*. `lint` is a genuine severity-2 kind —
`medaka lint --json` ships `{"code":"rule-…","kind":"lint","severity":2}` through
the same envelope — so the narrower rule is what keeps lint's kind intact.

Two rules, both paid for:

- **Do not leave the code `""` and let the conversion guess.** Until 2026-07-31
  `diagOfTypeWarning` (then `diagOfMatchWarning`) discarded the `TcDiag`'s code and
  recomputed one by prefix-matching the *rendered message*, with `otherwise =
  "W-NONEXHAUSTIVE"`. That is identity keyed on spelling — design law **L2**
  (`TYPECHECK-TARGET-ARCHITECTURE.md` §1) — and it happened to work only because the
  channel carried exactly two warnings with distinguishable prefixes; a third would
  have been silently relabelled a non-exhaustive-match warning. §5 below already
  prescribed authoring the code at the push; the conversion now simply carries it.
  (§5 is right about *where* the code is authored and wrong about *what* it is — it
  prescribes `W-NONEXHAUSTIVE` for **both** sites, which is incorrect for the
  unreachable-arm one. That site takes `W-UNREACHABLE-ARM`, per the table above.)
- **Do not demote an error to a warning by pushing severity 2 through
  `recordTypeError`.** The `typeErrors` channel is not a pure report: it arms
  `typeErrorsSticky` (which `hadTypeErrors` uses to abort `build`/`run`) and bumps
  `errorsDetected` (which `erredDuring` polls to gate inference — issue 1146).
  `recordTypeError` does both **unconditionally, without reading severity at all**,
  so such a "warning" keeps both of an error's side effects. The *side effects* are
  the reason; be careful with the rendering claim, because the sloppy version invites
  the wrong fix. It does **not** print as severity 2 today: `diagOfTypeError` binds
  the severity field to `_` and hardcodes `SevError`, so it prints severity 1 — it
  does not even look like the warning its author intended. Removing that hardcode
  would not rescue the idea either; it would print severity 2 and *still* abort the
  build and steer inference. `matchWarnings` has neither side effect; demote by
  moving the push to that channel.

⚠️ `matchWarnings` is control-coupling-free, which is **not** the same as
consumer-free. `hadMatchWarnings` (`compiler/types/typecheck.mdk`) answers "did the
last pass push any warning at all", and `compiler/tools/snapshot.mdk` reads it to
decide whether a rendered `# TYPES` section is `--bless`-able. A new warning that
fires on existing corpus code can therefore make snapshots that bless today stop
blessing — budget for that when you add one.

### Eval / runtime — `E-*` (`compiler/eval/eval.mdk`, `medaka run`)

Runtime errors surfaced by the tree-walking interpreter. Unlike the compile-time
stages these are reachable on a **well-typed** program (value-dependent). They are
formatted at the `runtimePanic` chokepoint (`eval.mdk`) into the located text
`file:L:C: runtime error [E-*]: <message>` and handed to the `noreturn` `panic`
extern (`kind` = `"error"`, `severity` = 1). See
`RUNTIME-DIAGNOSTIC-CHANNEL-DESIGN.md`. Internal-invariant panics (compiler-bug
asserts) stay **bare** and carry no code.

| Code | Meaning |
|---|---|
| `E-DIV-ZERO` | integer division by zero |
| `E-MOD-ZERO` | integer modulo by zero |
| `E-INT-OVERFLOW` | `Int` `+`, `-`, `*`, negation or `/` whose result is outside `intMinBound .. intMaxBound`; the message names the operation (`4611686018427387903 + 1 overflows Int`) |
| `E-INDEX-OOB` | list/array/string index out of bounds |
| `E-SLICE-OOB` | slice bounds out of range |
| `E-PANIC` | explicit user `panic` |
| `E-NONEXHAUSTIVE-MATCH` | `match` had no arm for the runtime value |
| `E-LET-REFUTE` | refutable `let` pattern failed |
| `E-VARIANT-UPDATE` | named-field update on a value built by a different constructor; no program `check` accepts reaches it (`T-VARIANT-UPDATE-BASE`), so it is the stop for a tree run unchecked |
| `E-NOT-A-FUNCTION` | applied a non-function value (borderline) |
| `E-MISSING-FIELD` | reserved — record-field miss (borderline; no live emit site on current tree, see design §5) |

### Emitter / physical identity — `E-PHYS-*` (`compiler/backend/wasm_symbols.mdk`, `compiler/backend/llvm_symbols.mdk`)

A module the emitter would write is refused when its physical identities do not
close: every function, type, global and element entry it names has to be declared
or defined exactly once, and every direct call has to supply the operand count the
definition takes. The Wasm emitter keeps a per-emission registry
(`SymbolRegistry`) and returns its defects to the emit driver instead of the module
text, so nothing is written. The driver renders them with
`renderSymbolDefects` (`compiler/driver/symbol_diags.mdk`) and `refuseSymbolDefects` (`compiler/driver/emit_diagnostics.mdk`) at
the binding whose emission found the defect, with the code leading the message, and
exits `emitDiagExitCode`, which `medaka build` forwards as a diagnostic. A binding
with no source position (the prelude-free probe entries) is reported by name under
`<unknown location>`. These are reachable on a well-typed program, as the runtime
`E-*` codes are, but they are compile-time refusals: each one names a compiler
defect, never a fault in the program. The gap census (`emitProgramGaps`) refuses
only the duplicate and shape codes; it writes no module, so a use need not find its
identity there. Record mode excuses only an identity whose definer recorded a gap.

The LLVM emitter keeps the same kind of registry over its one namespace of
functions and global variables (`emitProgram`, `emitProgramWithStats`,
`emitProgramRecord`, `emitProgramGaps`), refused by `refuseLlvmSymbolDefects`.
Every define, the declares it
writes for the other half of a prelude-object build, the value globals, the user
externs' and site traps' declares, and every direct call through `emitImplCall` or
`emitDirectTailCall` are registered. A whole module (no prelude object) may not leave
a generated symbol (`mdk_<fn>`, `mdk_impl_*`, `mdk_disp_*`) only
declared; a module half declares the other half's. Of these defects clang already
refuses a duplicate and an undefined call after the text is written; a call whose
shape disagrees with the prototype it does not refuse at all.

| Code | Meaning |
|---|---|
| `E-PHYS-DUPLICATE` | one function, type or global is declared or defined twice (for example `self` and `u__self`, which `gname` spells alike; in LLVM, the value global `@mdk_g_foo` and a function `g_foo`) |
| `E-PHYS-SHAPE` | a direct call supplies a different operand count from the definition's parameter count; in LLVM, a call's return or operand types disagree with the prototype, or a second declaration gives the name another prototype |
| `E-PHYS-UNCHECKED` | materialized physical text has a missing, changed or malformed call receipt, or a checked fragment contains another named call |
| `E-PHYS-UNDEFINED` | a call, `ref.func` or global access names an identity nothing in the module defines; in a whole LLVM module, also a generated symbol it only declares |
| `E-PHYS-UNDECLARED-TYPE` | a function is declared `(type $T)` and the type section declares no `$T` (#4528) |
| `E-PHYS-UNDECLARED-FUNCREF` | a `ref.func` in a body names a function no `(elem declare func …)` lists |

---

## 3. Diag ADT + threading mechanism

### ADT change

Today (`diagnostics.mdk:61`):
```
data Diag = Diag Severity String (Option Loc)
```
Proposed:
```
data Diag = Diag Severity Code String (Option Loc)      -- Code = alias for String
```
`Code` is a kebab string (no separate `Kind` field stored). `kind` in the JSON is
**derived** at render time from the code's prefix (`codeKind : Code -> String`),
so authors supply exactly one token. This keeps the ADT one field wider and every
construction site's change mechanical.

**20 `Diag Sev…` construction sites** exist across the compiler
(`diagnostics.mdk`, `medaka_cli.mdk`, `playground_main.mdk`,
`entries/playground_main.mdk`). Each already knows which stage produced the diag
(they map `ResError`/`(msg,loc)`/`ParseError` into `Diag`), so each supplies the
code from the per-stage helper below — not 20 ad-hoc literals.

### Where the code actually attaches (per stage)

- **Resolve — ZERO call-site changes.** `ResError` is already an ADT. Add one
  pure function `resErrorCode : ResError -> Code` (19 arms, beside `ppResError`),
  and at the two `Diag SevError (ppResError e) …` sites
  (`diagnostics.mdk:168`, `:408`) pass `(resErrorCode e)`. Two edited lines,
  one new function.

- **Typecheck — ~55 authored sites.** The three push functions are the only
  entry points. Change their signatures to take the code **first**:
  ```
  pushTypeError       : Code -> String -> <Mut> Unit
  pushTypeErrorOnce   : Code -> String -> <Mut> Unit
  pushTypeErrorOnceAt : Code -> Option Loc -> String -> <Mut> Unit
  ```
  The `typeErrors` ref becomes `Ref (List (Code, String, Option Loc))` and
  `checkProgramDiags`/`checkModulesDiags` propagate the code out. **All ~55
  `pushTypeError*` call sites gain a code argument** — this is the bulk of the
  authoring work, but it is mechanical (each site's kind is obvious from its
  message; see §1 table). The two `setRef matchWarnings` sites similarly gain
  `W-NONEXHAUSTIVE`/`W-UNREACHABLE-ARM` (SHIPPED 2026-07-31 — they were the last two
  push sites still passing `""`; see "Adding a typecheck-stage warning" above).
  *No chokepoint can infer these* — the message strings are
  built inline/by helpers, so the code must be authored at the push. (Signature
  variant considered and rejected: a single `pushTypeError code msg` wrapper that
  defaults the code — the language has no default args, so it saves nothing.)

- **Parse — ADT boundary.** Add a `Code` to `ParseError` (or derive at the single
  `ParseError → Diag` conversion by matching `"unexpected end of input"` /
  `!=`-message → `P-UNEXPECTED-EOF` / `P-BAD-NEQ`, else `P-PARSE`). Deriving at
  the boundary is 0 parser edits; adding the field is ~3 edits. Recommend
  **derive at the boundary** (parser messages stay untouched).

- **Lex — recover at the parse boundary.** `TLexError` surfaces as a
  `ParseError`; match the lexer messages there to emit `L-*` (else `P-PARSE`).
  Alternatively thread a code on `RawTok (TLexError …)`. Recommend the
  message-match at the boundary (contained). This is now **implemented** as
  `parseErrCode` (`compiler/driver/diagnostics.mdk`), so its `L-*` arms — not this
  bullet — are the pattern set; the TL;DR's grep enumerates them. The bullet said
  "the 4 lexer messages … (4 patterns)" long after there were more.

- **Guard warning (exhaust).** `checkGuardExhaustivenessWith : … -> List ExhaustWarning`.
  Map its output to `W-GUARD-INEXHAUSTIVE` at the two conversion sites in
  `diagnostics.mdk` (`:176`, `:441`).

**Authored-code call sites that must change: ~55 (typecheck) + 2 (match-warning
setRefs) ≈ 57.** Everything else (resolve 19 kinds, parse, lex, guard) attaches
via one helper function / boundary match with **0–3** edits each. `kind` is never
authored (derived from prefix).

---

## 4. Warning-range fix (ERROR-QUALITY Open decision §5)

**Confirmed (M2):** the loc IS snapshotted. `matchWarningLocs`
(`typecheck.mdk:2125`) is pushed in lockstep with `matchWarnings`, and
`checkProgramDiags` (`:9832`) returns `zipL matchWarnings matchWarningLocs` —
each warning already carries `(msg, Option Loc)` on the single-file path.

**Where the `{0,0}` is actually produced:** not in the accumulator but in the
**renderer** — `cjDiagnostic`'s warning arm (`diagnostics.mdk:528-537`):
```
cjDiagnostic path src (Diag SevWarning msg (Some (Loc _ sl sc _ _))) = jObject
  [ ("message", JString "\{path}:\{sl}:\{sc}: Warning: \{msg}")   -- loc baked into text
  , ("range",   cjRange 0 0 0 0)                                  -- dummy {0,0}
  , … ]
```
This is a deliberate oracle-compat artifact. The fix:
1. **Renderer:** collapse the special warning arm into the general arm so a
   `SevWarning` with a `Some loc` emits `("range", cjRangeOfLocIn index loc)` and a
   bare `message` (no `path:L:C: Warning:` prefix).
2. **Multi-module path:** `checkModulesDiags` currently returns `List String` for
   warns (drops the loc) and `foldModuleTc` (`:439`) wraps them with `None`.
   Widen the warn payload to `(String, Option Loc)` so multi-module warnings keep
   their span too.
3. **Guard warnings** (`checkGuardExhaustivenessWith : … -> List ExhaustWarning`) have no loc
   today (`None` at `:176`/`:441`). To give them a real span, thread the guard
   node's `Loc` out of exhaust — a larger change; acceptable to leave guard
   warnings positionless in Stage 1 (they still get `W-GUARD-INEXHAUSTIVE` + the
   whole-doc fallback), and fix the span in a follow-up.

This changes `check_json` warning output (a golden recapture — see §5) and is the
one place a warning JSON currently diverges from an error JSON.

---

## 5. GOLDEN-CHURN CENSUS (measured on prototype, then reverted)

Method: injected `[PROTOCODE]` into the `ppDiagCliSrc` header **and** added
`("code",…)/("kind",…)` to `cjDiagnostic`, rebuilt `make medaka`, ran the gates in
CHECK mode, counted differing goldens, then `git reset --hard`.

| Option | Renderer touched | Goldens changed | Which corpora |
|---|---|---|---|
| **JSON-only** | `cjDiagnostic` | **9** | `check_json` (9/9; 8 diagnostic-bearing + clean). LSP JSON goldens add a few more. `error_quality`, `native_cli`, `diagnostics` **unchanged**. |
| **CLI-shows-code** | `ppDiagCliSrc` header | **~100** | `error_quality` **35** (measured) + `native_cli/check` **~57** + the 9 JSON. `diff_compiler_diagnostics` stays clean **iff** the code is kept out of `ppDiag` (the loc-free diff form). |

Notes from the measurement:
- **Only type errors with a loc flow through `ppDiagCliSrc`.** Resolve errors
  render via `ppResErrorLocated`/`ppDiag` and did **not** pick up the header
  prefix — so a full CLI-code rollout also touches those renderers, i.e. the ~100
  is a floor if we want codes on *every* CLI line.
- `native_cli` is documented stale-prone (`AGENTS.md`); its 72/106-fail run under
  the prototype conflated real churn with staleness. Treat "~57 check goldens" as
  the recapture estimate, not a correctness signal.

**Recommendation:** **Stage 1 = JSON-only.** It reaches ERROR-QUALITY §5's bar
("add `code` and `kind` to every diagnostic" for the agent audience) at ~9-golden
cost, with zero perturbation to the human-facing CLI corpora. CLI `[CODE]` in the
header (per the §4 exemplars in ERROR-QUALITY) is a **separate opt-in** costing a
one-time ~100-golden recapture; sequence it after Stage 1 if the human-CLI code is
wanted. Keeping the code out of `ppDiag` is a deliberate lever that spares
`diff_compiler_diagnostics` in both options.

---

## 6. Stage 2 — `help` / `fix` scope

Already-computed suggestions that just need structured surfacing:

| Category | Already computed? | Stage-2 surfacing |
|---|---|---|
| **did-you-mean** (misspelled name) | **Yes** — `UnboundVariable String (Option Loc) (Option String)` carries the suggestion (3rd field) and `ppResError` already appends it | `help` = "did you mean `x`?"; **machine `fix`** = the identifier's own range + replacement (the range is the unbound-var loc). *First `fix` to ship.* |
| `!=` → `/=` | **Yes** — hardcoded parser hint | `help` + `fix` = replace `!=` span with `/=`. |
| **missing constraint** | Partially — message already says "add `Eq a =>`" | `help` prose; a machine `fix` needs the signature's insertion point (deferred). |
| **missing case** (non-exhaustive) | **Yes** — exhaustiveness computes the witness ctor(s) internally | `help` = "missing case: `None`"; machine `fix` deferred (insertion point non-trivial). |

Proposed `fix` shape (mirrors the LSP edit + `medaka lint --fix`):
```
data Fix = Fix Loc String            -- replace `Loc`'s span with the String
-- JSON: "fix": { "range": {…}, "replacement": "…" }
```
Add optional `help : Option String` and `fix : Option Fix` to `Diag` (or a
side-table keyed by push). **v1 machine `fix`: did-you-mean + `!=`→`/=` only**
(both are exact, single-span, agent-applicable). Everything else ships `help`
prose in Stage 2 and earns a `fix` later. This also gates whether `medaka check
--fix` becomes a thing (parallel to `medaka lint --fix`) — recommend deferring
that CLI surface until ≥2 `fix` categories exist.

---

## 7. Staged plan

### Stage 1 (codes + kind + warning-range; **size M**)
1. `Diag` gains `Code` (`data Diag = Diag Severity Code String (Option Loc)`);
   add `codeKind : Code -> String` (prefix → `lex/parse/resolve/type/warning`).
2. Resolve: add `resErrorCode : ResError -> Code` (19 arms); pass at the 2
   `ResError→Diag` sites. (0 resolver call-site changes.)
3. Typecheck: add `Code` param to the 3 push funcs + widen `typeErrors` ref;
   author the code at **~55** push sites + 2 match-warning sites
   (`W-NONEXHAUSTIVE`).
4. Parse/lex: derive `P-*`/`L-*` at the `ParseError→Diag` boundary (message
   match); guard warning → `W-GUARD-INEXHAUSTIVE` at its 2 conversion sites.
5. Warning-range fix (§4): renderer arm + multi-module warn-loc threading.
6. Render: add `code`+`kind` to `cjDiagnostic` (**JSON-only**; leave `ppDiag`
   and `ppDiagCliSrc` unchanged for minimal churn).
7. Recapture goldens: `check_json` (+ LSP JSON). Run `selfcompile_fixpoint`
   (C3a/C3b) + `run_gates.sh`.

### Stage 2 (help/fix)
8. `help : Option String` + `fix : Option Fix` on `Diag`; render into JSON.
9. Surface did-you-mean `fix` (from `UnboundVariable`'s 3rd field) + `!=`→`/=`.
10. `help` prose for missing-constraint / missing-case (witness already computed).
11. (Optional) `medaka check --fix`.

### Risk flags
- **No re-mint:** diagnostics/typecheck are self-compiled but **not the emitter**,
  so the checked-in seed is untouched — but the change perturbs compiler IR, so
  **`selfcompile_fixpoint` (C3a/C3b) must be re-validated** and any recaptured
  goldens re-committed. (Per AGENTS.md: fixpoint is the decisive semantics-
  preserving gate here.)
- **~55 authored codes** is the labor centre of Stage 1 — each is mechanical but
  must be reviewed against the §1 table so codes stay accurate (a wrong code is
  worse than none for the agent audience).
- **Multi-module warn-loc threading** widens `checkModulesDiags`'s return type —
  audit every caller (`typecheckPassReport`, LSP `analyzeProject`) for the shape change.
- **Code stability contract:** once shipped, codes are append-only. Document that
  in this file's header when Stage 1 lands.
