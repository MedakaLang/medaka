# frontend/ — source text to resolved, marked AST

**Status:** CURRENT — the lexer boundary below describes the extracted owners.

## What this directory is
The first four stages of the pipeline (`ARCHITECTURE.md` section 1): lexer, parser, desugar,
resolve, plus the marker and the pre-desugar guard-exhaustiveness check. It sits just above
`support/` in the layering (A1). It consumes source text and produces the surface AST, then the
desugared and resolved AST that `types/` infers over. Syntactic only: no type information.

## Parts
| Module | Owns | Entry points |
|---|---|---|
| `ast.mdk` | The surface (pre-desugar) AST nodes the parser builds; post-parse-only nodes are omitted by design | `Lit`, `Expr`, `Decl`, `Pat` |
| `ast_codec.mdk` | The compact s-expression codec for elaborated declarations and evidence rows: an `SExp` writer and a cursor reader that fails closed; imports `ast` and `support/` only | `declsSExp`, `readDecls`, `evEntriesSExp`, `readEvEntries`, `decodeEvEntries` |
| `parse_diagnostic.mdk` | Structured parse problems, locations, edits and rendering | `ParseDiagnostic`, `ParseDiagnosticKind`, `locateParseProblem`, `renderParseDiagnostic` |
| `lex_token.mdk` | Token and raw-token types, token descriptions, predicates and EOF-clamped token access | `Token`, `RawTok`, `describeToken`, `peekTok` |
| `parse_locate.mdk` | Token offsets and typed diagnostic locations; imports only `lex_token`, `parse_diagnostic` and `support/source_index` | `LexedText`, `locateOffset`, `locateTokenDiagnostic` |
| `parse_prescan.mdk` | The forms Medaka does not have (removed constructs, habits of other languages), found in the token stream before the grammar reads it, with their order of precedence | `prescanDiagnostic` |
| `parse_raw_string.mdk` | Raw string literals that end, or begin, where their writer did not mean them to | `rawStringEndedEarly`, `rawLiteralAfterDot` |
| `parse_hints.mdk` | Advice on a `match` arm that a layout mistake put out of place | `matchContinuationHint` |
| `lex_literal.mdk` | Literal and character decoding, escapes, and triple dedent | `readLiteral`, `readCharacter`, `dedentSegments`, `dedentTripleInterp` |
| `lex_number.mdk` | Number literals of every base, their range, and the errors of the spellings that are nearly one | `readNumber`, `missingWhole` |
| `lex_scan.mdk` | Raw scanning and invocation-owned cursor | `scanRaw`, `scanRawChars`, `scanRawUndedentedChars` |
| `lex_layout.mdk` | Indentation decisions and token/start/range projections | `applyLayoutTokens`, `applyLayoutStarts`, `applyLayoutRanges` |
| `lexer.mdk` | Tokenization facade and position adapters | `tokenize`, `tokenizeWithOffsetPairs` |
| `parse_positions.mdk` | Derives immutable declaration positions from tokens and spans | `Positions`, `DeclPos`, `positionsFromSpans` |
| `parse_engine.mdk` | Parse contexts, combinators, rollback and cue recording | `Parser`, `ParseContext`, `runPWith`, `mark`, `rewind` |
| `parse_result.mdk` | Immutable parsed declarations, positions, metadata and parse errors | `ParsedSource`, `ParseMetadata`, `ParseError`, `parsedDecls` |
| `parse_names.mdk` | Productions of one token, separators and the nesting limit, read by every grammar module | `identNameP`, `optTrailingComma` |
| `parse_types.mdk` | The grammar of types, effect rows, type parameters and kinds | `parseTy`, `sigTy`, `kindP` |
| `parse_patterns.mdk` | The grammar of patterns, and the reading of a parsed expression as a pattern | `parsePat` |
| `parse_exprs.mdk` | The grammar of expressions, statements, guards and `where`: one recursive family, with the stratified operator ladder | `parseBody`, `located` |
| `parse_imports.mdk` | The grammar of `import` and `export import` | `parseImport` |
| `parse_decls.mdk` | The grammar of top-level declarations | `parseDecl` |
| `parser.mdk` | From source text to declarations: entry points, positions, and the diagnostic of the token a parse stopped at | `parse`, `parseLocated`, `parseResult`, `parseSource` |
| `parse_recovery.mdk` | Bounded recovery over prepared tokens and strict parse results | `RecoveryLimits`, `defaultRecoveryAdmission`, `recoverSourcePairsWithIndex` |
| `recovery_result.mdk` | Immutable partial results, diagnostics and recovery budgets | `RecoveredSource`, `RecoveryStats` |
| `syntax_source.mdk` | Immutable original text, scanner comments, token coverage, strict parse and bounded recovery | `SyntaxSource`, `publishSyntax`, `renderOriginal` |
| `desugar.mdk` | Lowers sugar (guards, sections, interpolation, comprehensions, do, `?`, deriving) to the core AST; runs after parse, before resolve; owns the shared `mapExpr`/`mapDecl` traversal | `desugar` |
| `resolve.mdk` | The resolve stage: builds each module's `Env`, runs the checks, answers a `ResolvedProgram`; single-file and multi-module paths | `resolveProgram`, `resolveModulesToLines` |
| `resolve_error.mdk`, `resolve_error_text.mdk` | The errors the stage reports, and their wording | `ResError`, `ppResError`, `resErrorCode` |
| `resolve_env.mdk` | The names a module's checks look up | `Env` |
| `resolve_builtins.mdk` | The types, constructors and effects no module declares | `primitiveTypes` |
| `resolve_trust.mdk` | Which modules may name an internal extern | `TrustClass`, `moduleTrusted` |
| `resolve_suggest.mdk` | The did-you-mean of an unknown name | `suggestName`, `nearestAmong` |
| `resolve_refs.mdk` | The errors of one occurrence of a name | `checkVar` |
| `resolve_types.mdk` | The names in a written type | `checkType` |
| `resolve_exprs.mdk` | The scope walk over patterns, expressions and statements | `checkExpr` |
| `resolve_decls.mdk` | The names one top-level declaration refers to | `checkDecl` |
| `resolve_definitions.mdk` | Names defined twice, or in part | `duplicateErrors` |
| `resolve_imports.mdk` | What a module's import lines bring in, and their errors | `collectImports` |
| `resolve_origins.mdk` | The origin stamp: each type, constructor and interface occurrence names its declaring module | `stampTyOrigins` |
| `resolve_stamp.mdk` | The binding-reference stamp | `stampDeclWith` |
| `let_order.mdk` | The order a local binding group (`where`) runs in: a stamped group's members, a value after every value it reaches, ties by source position; called by the binding-reference stamp | `orderLetGroup` |
| `visibility.mdk` | A module's export surface, built from its declarations and the surfaces of the modules it re-exports; imports no resolver state | `ModuleExports`, `buildExportsWith`, `coreExports` |
| `marker.mdk` | Rewrites interface-method and constrained-function occurrences to marked nodes; not on `check`/`run`/`build` (typecheck marks per binding group) | `markWithPrelude` |
| `exhaust.mdk` | Guard-fall-through check on the raw pre-desugar AST via the pattern-matrix `useful` recursion; match exhaustiveness is in `types/` | `checkGuardExhaustivenessWith` |
| `exhaust_search.mdk` | The search that answers a pattern-matrix question the direct recursion of `exhaust.mdk` is too slow on: it splits the column the narrowest row needs, answers equal matrices once and has a budget; imports only `ast` and `support/` | `newSearch`, `searchUseful`, `searchSpent` |
| `decl_heads.mdk` | A module's declarations as an importer sees them: every function clause, impl method, `test`, `prop` and top-level `let rec` clause keeps its name, patterns, signature and location and loses its body, which becomes a head body `isHeadBody` recognises; a top-level function the `kept` predicate names and an interface's default methods stay whole; imports `frontend.ast` only | `declHeads`, `hasHeadBody`, `isHeadBody` |

Match-arm commitment belongs to the parser. Optional continuation advice belongs
to `parse_hints`: `matchContinuationHint` receives tokens, offset pairs, line
starts and the match and arm token positions, and returns a diagnostic kind.
It recognizes only balanced parenthesized arrow islands with a supported header
anchor and an immediately following plausible arm. Shared pattern/expression
forms and uncertain shapes suppress advice. An invocation-owned tab flag suppresses
advice when source contains a tab; a root `->` before a following arm also
suppresses it. The flag retains neither source nor provider. Each attempt visits at most 4096
tokens and bounds delimiter depth; it retains no parse context or source index.
The advice is conditional and cannot decide acceptance.
| `parse_cache.mdk` | Source-keyed memo of the implicit prelude parse | `parsePrelude` |
| `desugar_cache.mdk` | Source-keyed memo of the desugared prelude, a sibling tier above `parse_cache`, bounded at four entries. An entry is either a tree minted under a fresh generation, or a pending decoder for the text's shipped tree (`registerPreludeDecls`) that runs on the text's first demand and falls back to parse and desugar when it yields nothing. `preludeGeneration` returns the generation pair of the two prelude texts, the key the prelude caches are keyed by | `desugaredPrelude`, `desugaredPreludeKey`, `preludeGeneration`, `registerPreludeDecls` |

## Lexer boundary

The lexer facade delegates raw scanning and literals to `lex_scan` and
`lex_literal`, and layout to `lex_layout`. Their dependency graph is acyclic: lexer calls lex_scan and
lex_layout; lex_scan calls lex_number and lex_literal, and lex_number calls lex_literal; both lex_literal and lex_layout use
lex_token, which depends on parse_diagnostic and ast. The owners may use
support char, util and stage_count and selected stdlib functions; they must not
import parser, driver, tools, types, IR or backend. The facade alone retains its
existing source-index position adapters. SourceIndex holds coordinates, not source
text: scanning takes a String or Array Char, never constructs or forces an index,
and diagnostic/recovery callers retain their lazy index provider.

- **lex_literal** owns plain and triple literal segments, character and escape
  decoding, range copying and triple dedent. Its public data are
  LiteralFlavor (PlainLiteral, TripleLiteral), LiteralPart (InitialLiteral,
  ContinuedLiteral), LexError (diagnostic kind and start/end offsets),
  LiteralCursor (position, opening quote, flavor, part, leading raw LF and
  inside-hole flag), LiteralStop (LiteralClose or LiteralHole), and LiteralRead
  (decoded segment, next offset, stop and leading raw LF). Its functions are
  `readLiteral : Array Char -> LiteralCursor -> Result LexError LiteralRead`,
  `readCharacter : Array Char -> Int -> Result LexError (String, Int)`,
  `copyCharRange : Array Char -> Int -> Int -> String`,
  `dedentSegments : List String -> List String`, and
  `dedentTripleInterp : List RawTok -> List RawTok`. Segment builders batch
  owned fragments and join once; they do not append per character or retain the source.
- **lex_number** owns numbers: `readNumber : Array Char -> Int -> Result LexError
  (Token, Int)` answers the token and the offset after it. A value is accumulated as
  two 32-bit halves, which decides between `TInt`, `TWideInt` and the overflow error.
- **lex_scan** owns raw scanning, identifiers, operators, comments and
  newlines. Its exports are `scanRaw : String -> List RawTok`,
  `scanRawChars : Array Char -> List RawTok`, and
  `scanRawUndedentedChars : Array Char -> List RawTok`; the last serves comment
  collection without dedent or layout. There is no separate recovering scanner.
  A CodeFrame or HoleFrame (literal flavor, opener offset, positive brace depth
  and the frame the literal was read in) replaces signed-depth flavor encoding.
  A string inside a hole opens holes of its own: its HoleFrame wraps the outer
  one, and closing its last hole returns there. Triple interpolation opener
  metadata survives dedent, and the dedent pass (`dedentTripleInterp`) skips a
  literal nested in a hole when it groups the outer literal's segments.
  Each scan owns a cursor with the source and two refs, for position and frame. The
  `scanAll` loop takes one raw token from `scanOne`
  per iteration. Tail-modulo-cons bounds its stack use in native and Wasm.
  The terminal `REnd` carries the source length in characters, including trailing
  whitespace and comments.
- **lex_layout** owns extern-clause breaks, layout and the final filter. Its
  exports are `applyLayoutTokens : List RawTok -> List Token`,
  `applyLayoutStarts : List RawTok -> List (Token, Int)`, and
  `applyLayoutRanges : List RawTok -> List (Token, Int, Int)`. One private
  engine emits only the requested projection, without allocating unused
  coordinates. Layout closes each remaining block at the offset carried by `REnd`.

The facade retains these current public functions:

```text
tokenize : String -> List Token
tokenizeWithLines : String -> (List Token, List Int)
tokenizeWithOffsets : String -> (List Token, List Int)
tokenizeWithOffsetPairs : String -> (List Token, List (Int, Int))
collectComments : String -> List Comment
commentLine : Comment -> Int
commentCol : Comment -> Int
commentText : Comment -> String
offsetToLineCol : String -> Int -> (Int, Int)
offsetsToLines : Array Char -> List Int -> List Int
isThenTok : Token -> Bool
isElseTok : Token -> Bool
```

It also retains Comment, Token and BracketFrame re-exports, token renderers,
lineStartsOf and offsetToLineColFast. BracketFrame belongs to layout; isThenTok and isElseTok belong to lex_token and
are re-exported by the facade. The former scanner and literal bodies and the
parallel layout and filter twins were deleted from the facade. It retains
delegation and comment/position adapters. The dedicated nested-interpolation
diagnostic is implemented.

The prototype's matched batches measured complete ordinary-source tokenization
at 1.191x, 1.094x and 1.216x baseline: the accepted tradeoff permits up to
1.35x time and 1.05x allocation for matched batches while removing literal
quadratics. Allocation doubling is bounded at 2.30 and output-only retained
heap at 1.10x baseline plus 64 KiB. Coordinates remain decoded-character offsets;
UTF-16 projection stays with SourceIndex.

## Laws that bind it
- **A1** — frontend imports only `support/` (and stdlib); it must not know Core IR, LLVM or any CLI verb.
- **A2** — `ast.mdk` carries no mutable field in the destination; today the typechecker writes dispatch routes into `Ref` cells that `ast.mdk` declares, which Phase 1 of the playbook removes.
- **A9** — the import closure of `frontend/ast.mdk` is a committed golden; adding an import to it fails the check.
- **A8** — a new frontend subsystem is a new module, as `parse_cache` and `desugar_cache` were.
- **A11** — frontend mints every identity. Desugar mints a `BinderId` for each local binder; resolve mints the `Ident` of each declaration and is the one stage that turns a spelling into an identity, through `name_scope` (the ladder) over `visibility` (export surfaces). Resolve returns errors and, in the `ResolvedProgram`, each module's scope; `name_scope` answers values, methods, constructors, types, interfaces and effect labels, as `Ident`s under the module's own key, for callers that ask, and the stamps that do exist (`stampTopScope`, `stampGraphTyOrigins`) are called from `types/`. The binding-reference stamp answers a spelling its locals and its top table miss from the module's scope (the reference answer `ScopeAnswers.saReference`, filled by `tc_mark.referenceFrom`), so an imported, prelude, `$core.n`, alias-qualified or constructor occurrence outside core becomes `ERef n (Global i)` with its spelling unchanged. The origin stamp (`stampGraphTyOrigins`) reads the same scope for types, interfaces and effect labels (`ScopeAnswers.saNamespace`; the prelude rung answers the runtime catalog's signatures through `saPrelude`), and resolve's check of a constructor-spelled occurrence asks it too, so one producer answers each name. Core's scope is built by `resolvedCoreScope` and answered under `""` and `core` alike. The runtime catalog answers at the prelude rung (rung 5) as `Ident NsValue runtime n`. Validator clause 1's term half runs on every accepted module (`resolved_check.UnresolvedName`, `clauseOneIn`). `EMethodAt` and `EDictAt` carry the `NameRef` of the occurrence they mark: the `ERef`'s the mark pass read, or the builtin class's for an operator or literal; an `EVar` is left unmarked. Clause 1's origin half runs with the term half, in the same body walk, and resolve fills every constructor and record head's `TyConOrigin` from the scope's answer (the constructor first, the type namespace for a record head): an alias-bearing module's heads in the alias strip, from the spelling written, and every other head in the term stamp, which runs after the strip.

## Boundaries and checks
- `parse_locate` is the single owner of token offset and EOF location rules. The
  parser, the pre-scan and the raw-string scan all call it; parser adapters wrap typed diagnostics as
  `ParseError`. `parse_prescan`, `parse_raw_string` and `parse_hints` depend only on
  token, lexer, diagnostic, location and support modules, never grammar or tools. The index
  provider of a `LexedText` is invocation-owned and does not escape. The parser's
  own prescan functions are adapters over `prescanDiagnostic`.
- Recovery owns current-source partial syntax in `parse_recovery` and
  immutable `recovery_result` values. It drives the strict declaration grammar
  at trustworthy root fences, stops at ambiguous delimiters or terminal lexical
  errors, and never sends partial results to semantic or execution pipelines.
  Snapshot identity and UTF-16 projection remain tool responsibilities.
- `test/arch_boundaries_test.mdk` pins layering edges, module-level cells, the hooks record and the leaf-module import closures.
- `test/arch_goldens/closure.frontend.ast.golden` is the closure of `ast.mdk`; `layering.golden` and `cells.golden` are the repo-wide counts.
- `test/arch_ratchet.sh` fails a rise in any pinned number unless a commit trailer names it.
- `test/stage_counts_test.mdk` pins per-stage work counts (`test/arch_goldens/stage_counts.golden`).
- Lexer, parser and desugar outputs are pinned by the snapshot corpus (`[T-SNAPSHOT-SELF]`).

## Where the design lives
- `ARCHITECTURE.md` and `ARCHITECTURE-PLAYBOOK.md` for the laws and the plan (`A2` is playbook Phase 1).
- `docs/spec/SYNTAX.md` and `docs/spec/LAYOUT-SEMANTICS.md` for syntax and layout ground truth.
- `ERROR-QUALITY.md` and `DIAGNOSTIC-CODES-DESIGN.md` for diagnostics wording and codes.

## Traps
- `[P-DESUGAR-FIRST]` — desugar runs before resolve and typecheck; sugar-shape checks must run on the raw AST.
- `[P-NO-MARK-PASS]` — `markWithPrelude` is not on a production verb.
- `[T-LAYOUT-SPEC]` — a token stream the parser cannot consume is a parser bug.
- `[T-GLOBAL-TABLE]` — a new AST constructor means auditing every `_ =>` arm.
- `[DG-REMOVED]` — removed syntax is a hard parse error, not a warning.
