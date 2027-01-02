# tools/ — one module per user-facing tool: check, fmt, lint, test, doc, lsp, mcp, gate

**Status:** CURRENT — re-derived from source at `ffd3bdb65897da35db70d06dbb5df3df35d884d7` on 2026-10-15. The `lint*` rows were re-derived at `0b4dd5bb05916f91a392e47493ef4421a0881387` on 2026-10-29. When it drifts, re-derive; do not patch.

## What this directory is
The verbs and services built on the pipeline (`ARCHITECTURE.md` section 1), at the top of A1 beside
`driver/`: `driver/medaka_cli.mdk` dispatches to them, and nothing below imports them. Each tool
parses, desugars and checks its own input; the destination is that all of them read one memoized
set of entries (#4141).

## Parts
| Module | Owns | Entry points |
|---|---|---|
| `check_verb.mdk` | `medaka check`: its flags, the load and front-end run of its target, the text and JSON reports, and their exit codes | `runCheckCmd` |
| `fmt_verb.mdk` | `medaka fmt`: its three modes over files and directories, and what each reports | `runFmtCmd` |
| `codemod_verb.mdk` | `medaka codemod`: a named transform run over files, as a dry run, a rewrite or to stdout | `runCodemodCmd` |
| `build_verb.mdk` | `medaka build`: its flags, the target profile it builds for, and its report as text or as the diagnostics envelope; the build is `driver/build_cmd.mdk` | `runBuildCmd` |
| `test_verb.mdk` | `medaka test`: its flags read into `TestOptions`, and the forms of its target | `runTestCmd` |
| `doc_verb.mdk` | `medaka doc`: one file to stdout, or a library written as pages, an index and an inventory | `runDocCmd` |
| `policy_verb.mdk` | `medaka check-policy` and `medaka manifest`, over the one load and analysis both answer from | `runCheckPolicyCmd`, `runManifestCmd` |
| `lint_verb.mdk` | `medaka lint`: its flags, the pairings it refuses, the registry views, the baseline and exemption files | `runLintCmd` |
| `snapshot_verb.mdk` | `medaka snapshot`: its flags, the one mode a run needs, and the scope `--bless` must name | `runSnapshotCmd` |
| `check.mdk` | The composed front-end pass parse, desugar, resolve, exhaust, typecheck | `runCheck`, `runCheckFromDecls` |
| `check_policy.mdk` | `medaka check-policy`: does an entry's effect summary fit an allow list; the entry analysis of one elaboration, keyed or not, which `run` also reads | `analyzeProgram`, `analyzeKeyedReport`, `runCheckPolicy` |
| `target_check.mdk` | Does an entry fit a target profile; a refusal is one located diagnostic | target-capability check |
| `target_parse.mdk` | The file a `medaka test` run is over (`TestTarget`), and its one parse, desugar and comment scan per process | per-process memo |
| `printer.mdk` | Source text from the AST, without comments: an expression, a declaration, a program | `exprToString`, `declToString`, `programToString` |
| `printer_doc.mdk` | The Wadler/Leijen document algebra and its layout engine | `Doc`, `render` |
| `printer_comments.mdk` | The comments a declaration is printed with, and how far a construct may claim one | `setComments` |
| `printer_spans.mdk` | The source lines a node covers, and the lines layout units start at | `exprSpan`, `setUnitStarts` |
| `printer_pieces.mdk` | A run of layout units with the comments and blank lines between them | `pieceDocs`, `delimitedPieces` |
| `printer_literals.mdk` | A literal as source, with its escapes | `printLit` |
| `printer_types.mdk` | A type as source, as a document and on one line | `printType`, `ppTy` |
| `printer_patterns.mdk` | A pattern as source | `printPat` |
| `printer_precedence.mdk` | How tightly an operator and an expression bind | `exprPrec` |
| `printer_shapes.mdk` | The shape of an expression, which decides how it is laid out | `isDelimitedBody` |
| `printer_expr.mdk` | An expression as source, with its blocks, arms, guards and bindings | `printExpr` |
| `printer_decl.mdk` | A declaration as source | `printDecl` |
| `fmt.mdk` | The comment-preserving formatter over `printer.mdk` | `formatParsed` |
| `fmt_faithful.mdk` | Whether formatted text still says what its source says: the same declarations, each comment beside the same code | `sameProgram`, `sameDecl`, `commentsKept` |
| `literal_spelling.mdk` | How a literal was written, kept across a rewrite: block and raw strings after `fmt` and in the text of a lint fix | `restoreVerbatimLiterals`, `respell` |
| `lint.mdk` | The `medaka lint` facade: re-exports the framework, registry and runner surface the CLI, MCP and tests consume; holds the `--fix` driver | re-exports, `fixSource` |
| `lint_core.mdk` | The framework's data types: `Finding`, `Fix`, `FixEdit`, `Applicability`, `Fixability`, `Directive`, `FileFacts`, `Rule`, `ProjectRule`, `Summary`, `RuleCheck`, `Ctx`, `Visitor`, `RuleMeta`, `StdlibIndex`; imports no rule, registry or runner; its closure still holds about 100 `types.*` modules, reached through `frontend.exhaust` (`Oracle`) and `tools.printer` (`ppTy`), pinned by `test/arch_goldens/closure.tools.lint_core.golden` | types |
| `lint_index.mdk` | The declaration index: one row per declared name (stdlib and project scopes), per-file row shards, and the abstract `ProjectIndex` whose every accessor asks a `Query` through one function, so a recording index logs each question with a digest of its answer; imports nothing from `types/` | `ProjectIndex`, `rowsNamed`, `recording`, `answersHold` |
| `lint_shared.mdk` | Helpers used by more than one lint module: rule-name constants, location helpers, the directive parser, stdlib path predicates | shared helpers |
| `lint_scope.mdk` | The per-file scope model: every binder with its kind and span, every identifier use resolved to its binder, unused local binders and import-member use counts; built on `frontend.ast_walk`, forbidden to import `types.*` or `tools.refindex`; built as a `FileFacts` memo only for a rule whose `needs` lists `NeedsScopes` | `FileScopes`, `binderOf`, `unusedBinders`, `importUses` |
| `lint_dup.mdk` | The duplicate-body occurrence engine: per-clause facts, the buckets of equal keys and the cross-file join | `dupOccsOfClauses`, `dupJoin`, `bucketsWhere` |
| `lint_list_shape.mdk` | Which library function a hand-written recursion over a list is | `clauseMapFnOf`, `libraryLoopOf` |
| `lint_signature.mdk` | The declared signatures of a file and the form in which two of them compare equal | `sigTyMapOf`, `tyCanon` |
| `lint_walk.mdk` | The lint runner: the one visitor walk per file, per-file facts, the autofix driver, filters, inline suppressions, the project-rule runner, index builders and the index cache key; imports `lint_registry`, since running a rule means reading the registry's lists | `lintProgram*`, `runVisitors` |
| `lint_fix.mdk` | The `--fix` edit pipeline: resolves each fix's span edits against the source snapshot, applies the non-overlapping subset the applicability limit allows, re-parses; imports no rule, registry or runner (the caller passes the linter in) | `applyFixes`, `parenIfNeeded` |
| `lint_hints.mdk` | The rewrite-hint engine: compiles a row `lhs ==> rhs` once per process and on first use, matches it against expressions with metavariables, and builds the finding and its span fix; imports no rule, registry or runner | `HintRow`, `compileHints`, `hintVisitors` |
| `lint_pins.mdk` | Whether the type of an expression stays decided once a fix removes the operation around it; a fix that leaves it open is `Unsafe` | `pinsOf`, `trustUnpinned` |
| `lint_registry.mdk` | THE REGISTRY: `allRules`, the project-rule registry and rule-name selection; one `import ... as Alias` and one `Alias.rule,` line per rule | `allRules`, `allProjectRules`, `allRuleNames` |
| `lint_rule_<name>.mdk` | One universal lint rule per module, exporting `rule`; may not import another rule module, the registry or the runner | `rule` |
| `lint_rule_internal_<name>.mdk` | One internal-scope rule (this repository's conventions) per module, exporting `rule`; same import limits | `rule` |
| `lint_cmd.mdk` | The `medaka lint` engine: targets, cached pass, project-rule tier, JSON | lint engine |
| `lint_cache.mdk` | The on-disk per-file cache behind `lint --cache`: sexp shards keyed by content and binary, with two finding groups, per-rule summaries, and the index fingerprint plus the recorded index answers the index-reading group depends on | content-keyed shards |
| `lint_baseline.mdk` | The per-file, per-rule finding-count baseline | `--baseline` reader |
| `lint_settings.mdk` | `medaka-lint.toml`: which settings file holds a linted file, and what it says | `settingsOf` |
| `lint_changed.mdk` | `medaka lint --changed`: the findings a change added, by linting each changed file as it is and as the commit has it | `changedTargets`, `lintChanged` |
| `codemod.mdk` | Named source-preserving AST transforms and their registry | codemod registry |
| `codemod_decl.mdk` | A file's text without a declaration, or with another text in its place | `deleteDecls`, `replaceDecl` |
| `doc.mdk` | `medaka doc`: doc-comment extraction and Markdown rendering, single file or library | `runDoc`, `renderModulePage` |
| `doc_names.mdk` | `medaka doc --check`: the names in a page's prose that the page does not show | `pageFaults`, `namesEverywhere` |
| `docs_cmd.mdk` | `medaka docs`: what a topic selects in the installed documentation, and how it is printed | `docsHelpText`, `runDocsCmd` |
| `docs_catalog.mdk` | The documentation read from a directory as entries: library names, guide and syntax sections, diagnostic codes, idioms. `medaka docs` and `agent-service/` both read it here | `Catalog`, `DocEntry`, `loadInstalled` |
| `docs_search.mdk` | The ranked search over those entries | `search`, `Hit`, `namesOf` |
| `docs_text.mdk` | One entry as Markdown | `entryText`, `importLine` |
| `lsp.mdk` | The language server `medaka lsp`: the capabilities it advertises, the dispatch of each request and notification, the code actions of a document, and the session loop | `runServer` |
| `lsp_message.mdk` | The JSON-RPC messages of the server: framing, envelopes, field access, cancellation, and the session log | `writeMessage`, `waitingMessages` |
| `lsp_documents.mdk` | What the server holds between messages (`Docs`), and the source and parse caches its project loads read | `Docs`, `docsGet`, `bufferDecls` |
| `lsp_placement.mdk` | The file a document's URI names, the project it is in and its trust, and the names an open document goes by | `placementOf`, `ledgerKey`, `nameOfPath` |
| `lsp_env.mdk` | The names a checked document can write with their schemes, and the scheme of the name written at a place | `HoverEnv`, `hoverSchemeAt` |
| `lsp_document_env.mdk` | The env of an open document: what its last publish kept, or a drive over it or its project; the project load that reads open buffers | `hoverEnvFor`, `editorProjectLoad` |
| `lsp_analysis.mdk` | The check of an open document, and its diagnostics by the owner that states them | `analyzeDocument` |
| `lsp_sync.mdk` | The open, change, close and watched-file notifications: which documents are analysed again, and what is published | `publishEdit`, `handleDidClose` |
| `lsp_asked.mdk` | The name under a request's cursor, asked of the project its document is in | `askedOf`, `projectDocument` |
| `lsp_hover.mdk` | Hover, and the type of the name at a position, which `mcp_explain.mdk` asks for too | `handleHover`, `typeAtPoint` |
| `lsp_completion.mdk` | Completion | `handleCompletion` |
| `lsp_inlay_hints.mdk` | The inferred types shown after unsigned top-level names | `handleInlayHint` |
| `lsp_semantic_tokens.mdk` | The semantic tokens of a source | `handleSemanticTokens` |
| `lsp_formatting.mdk` | Formatting of a document and of a range of it | `handleFormatting` |
| `lsp_navigation.mdk` | Definition, references and document highlights | `handleDefinition` |
| `lsp_client.mdk` | What a client says of itself when a session starts, and the files the server asks it to watch | `Client` |
| `lsp_rename.mdk` | Rename in an editor: its requests, and the edits of a checked rename as versioned document edits | `handleRename` |
| `rename_check.mdk` | A rename planned by `agent_rename.mdk` and kept only when the files it reaches still check; `medaka_rename` and the language server both ask it | `checkedRename` |
| `lsp_imports.mdk` | The quick fixes that import a missing name | `importActions` |
| `import_edit.mdk` | The edit that adds an import to a source, into an import of the module when there is one | `importEdit` |
| `signature_site.mdk` | The application around a cursor, read off the tokens: what it applies and which argument the cursor is at | `callSiteAt` |
| `lsp_signature.mdk` | Signature help: the application around the cursor, and its type as a signature with its parameters marked | `handleSignatureHelp` |
| `lsp_folding.mdk` | The folding ranges of a source, read off its tokens | `foldsOf` |
| `lsp_symbols.mdk` | The symbols of a document, and the declarations of its projects that a workspace query is near | `handleDocumentSymbol`, `handleWorkspaceSymbol` |
| `format_range.mdk` | The formatter's edits for some lines of a source | `rangeEdits` |
| `lsp_names.mdk` | What a name under an editor's cursor is and where its places are, asked of a snapshot | name under the cursor |
| `file_names.mdk` | The names a file binds that the reference index holds no binder of: an import's qualifier, a declaration's type variables | qualifier, type variable |
| `completion_site.mdk` | What stands at a completion request's cursor, read off the text around it | completion site |
| `receivers.mdk` | A source with the expressions that fields are read from bound to names, so that the checker gives their types | field receiver |
| `source_repair.mdk` | A source in the middle of an edit, with what does not parse left out in place | source repair |
| `lsp_harness.mdk` | A native harness driving the `medaka lsp` binary over JSON-RPC | test harness |
| `agent_explain.mdk` | What may be said of the interface dispatches at a source position, from the typechecker's record | `explainAt` |
| `mcp_check.mdk` | The MCP tool `medaka_check`: which files its arguments ask for, and one answer of their check, formatting and style findings | `runCheckTool` |
| `mcp_programs.mdk` | Files checked each as a program of its own, none twice, and their diagnostics as one document | `checkedPrograms` |
| `mcp_format.mdk` | The formatting a `medaka_check` call asks for with `fix` | `fmtFiles` |
| `mcp_lint.mdk` | The style findings a `medaka_check` call asks for with `lint` | `runLintTool` |
| `mcp_find.mdk` | The MCP tool `medaka_find`: the choice among its answers, a file's outline, and what the server holds between calls (`McpState`) | `findReply` |
| `mcp_explain.mdk` | The MCP tool `medaka_explain`: the type at a position or of a name on a line, beside the dispatch there | `runExplainTool` |
| `mcp_dispatch.mdk` | The dispatch half of the MCP tool `medaka_explain`: the traced check, and its answer as JSON and as text | `explainReply` |
| `mcp_changed.mdk` | The check of a change for `medaka_check` and `medaka check --changed`: the files git says changed, each checked with its project's dependents | `changedFiles`, `checkWithDependents` |
| `mcp_run_tests.mdk` | The MCP tool `medaka_test`: the run of a file's tests, and the report as JSON | `runTestTool` |
| `mcp.mdk` | `medaka mcp`: the MCP server's handshake, its tool registry and the session loop | `runMcpServer`, tool registry |
| `mcp_wire.mdk` | How the MCP server writes: messages to stdout, its own words to stderr, and the log of its calls | `writeMessage` |
| `mcp_notices.mdk` | What a result says of the server that made it: a stale binary or prelude, and the worker's identity | `noticedResult` |
| `request_id.mdk` | The id of a JSON-RPC message that does not parse, for the answer it still gets | `requestIdIn` |
| `mcp_reply.mdk` | A tool's answer, and the result it becomes in the style of the session | `ToolReply`, `toolResult` |
| `mcp_schema.mdk` | The JSON Schema of an MCP tool's arguments, and the readers of `paths` | — |
| `mcp_navigation.mdk` | The MCP navigation tools' schemas, argument decoding and JSON | — |
| `refindex.mdk` | The builds of the whole-project reference index under references and rename: from an entry's imports, or from every file of a project | `buildRefIndexDisk`, `buildRefIndexProjectDisk` |
| `refindex_data.mdk` | A built reference index, and the questions asked of it | `RefIndex`, `defsOf`, `usesOf` |
| `refindex_keys.mdk` | The keys the index files a name under, by what the name resolves to | `mkKey`, `scopeSlot` |
| `refindex_context.mdk` | The state of an index while it is built, and the questions a module asks of the ones before it | `Ctx` |
| `refindex_sites.mdk` | The token a name is written at, read off the places the parse gives | `patBinders` |
| `refindex_record.mdk` | What a name in one module resolves to, and the record of its declarations and uses | `Walk`, `resolveIn` |
| `refindex_walk.mdk` | The uses in expressions, patterns and types | `walkExpr` |
| `refindex_defs.mdk` | The names a module's declarations declare | `collectDefs` |
| `refindex_decl_walk.mdk` | The uses in declarations, `impl` heads and imports | `walkDecls` |
| `refindex_exports.mdk` | What a module exports, its own names and those it re-exports | `registerExports` |
| `refindex_imports.mdk` | The names a module's imports bring in scope | `processImports` |
| `refindex_prelude.mdk` | The names of `core` and `runtime` every module has in scope | `seedPrelude` |
| `refindex_module.mdk` | One module indexed after those it imports | `indexParsed` |
| `refindex_order.mdk` | The files of a project, and its modules in dependency order | `topoOrderModules` |
| `refindex_held.mdk` | The index built again after an edit, from what is kept of the modules nothing changed for | `buildSymbolIndex` |
| `packed_index.mdk` | A reference index packed into flat arrays, one file at a time, and the packs of every file assembled into the index a server holds between calls | packed index |
| `agent_symbols.mdk` | Snapshots of a project's sources, and search, definition, references and implementations over their reference index; matches a position by its token and resolves no name itself | snapshot, symbol handle |
| `run_cmd.mdk` | Loads and checks the program for `run`, applies the target profile and hands the checked entry to the selected engine | `runRunCmd`, `runHelpText` |
| `run_args.mdk` | Run prefix flags, bytecode by default or the explicit tree evaluator, and the program argument boundary | `runEngine`, `runArgvFilter`, `runTargetFlag`, `runFlagGiven` |
| `run_drive.mdk` | Selects the interface files required by the run engine and elaborates the entry with the keys loaded for its graph | `runDriveFor`, `seedRun`, `elaborateRun` |
| `run_finish.mdk` | Assembles the executable program from its checked report, and completes execution and diagnostics for the selected engine. | `finishRun`, `checkedRunProgram` |
| `run_cache.mdk` | The bytecode object a VM run prepared, kept on disk with the warnings it printed and found again by a hash of the run's inputs | `CachedRun`, `runCacheKey`, `readCachedRun`, `writeCachedRun` |
| `vm_report.mdk` | Pre-rendered VM runtime diagnostic templates | `VmReportSpec`, `VmReport`, `prepareVmReport` |
| `vm_run.mdk` | Compiles and executes checked run trees, closed or linked against the package in the binary. The linker normally lowers only user modules. For stdlib modules served from interfaces, it uses declaration identities from the same typecheck drive. Named whole-program cases request a full drive. | `PreparedVm`, `ClosedVmInput`, `compilePreparedVm`, `prepareExecutedVm`, `prepareExternalVm`, `LinkCounts`, `LinkLowering`, `runPreparedVm`, `prepareRunVm`, `runPreparedReporting`, `VmLinkPolicy`, `LinkVerdict`, `vmLinkVerdict`, `ServedStdlib`, `runScalarObject` |
| `repl.mdk` | The self-hosted REPL | REPL loop |
| `new_cmd.mdk` | `medaka new`: project scaffolding, and the README and `AGENTS.md` a project starts with | `newProject` |
| `fetch_cmd.mdk` | `medaka fetch`: fills the package cache with the git entries a project's graph lacks; the one module that runs a networked `git` | `runFetch`, `remoteRefs`, `fetchEntry`, `isNotFetched` |
| `add_cmd.mdk` | `medaka add`: pins one git dependency of the working directory's project, fetching it and what it needs | `runAdd` |
| `regions_cmd.mdk` | `medaka regions`: runs a program built with no region site, and built with every function one, chooses the functions whose regions hold much and copy out little, and writes them as the placement `medaka build` reads | `runRegions`, `chosenSites`, `limitsFor` |
| `regions_verb.mdk` | `medaka regions`: the two builds it profiles, made as `build` makes them and handed to `regions_cmd.mdk` | `runRegionsCmd` |
| `syntax_cache.mdk` | Session-owned bounded FIFO reuse of exact prepared syntax | `lookupSyntax`, `insertSyntax`, `invalidateSyntax` |
| `source_edits.mdk` | Validate and apply immutable source edits | `validateSourceEdits`, `applySourceEdits` |
| `snapshot_syntax.mdk` | Binds a source revision to admitted syntax and the shared source index, or budget metadata alone | `prepareSnapshotSyntax`, `snapshotSyntaxSource` |
| `snapshot.mdk` | `medaka snapshot`: the in-process snapshot runner | snapshot verb |
| `vm_test_probe.mdk` | Writes a prepared test object and its entry index, and executes one section in a fresh process | `writeVmProbe`, `executeVmProbe` |
| `test_cmd.mdk` | `medaka test` of one file: its gate, trees and phases in order, printed or returned as data | `runTest`, `runTestGradedReport` |
| `test_options.mdk` | What a caller asks a `medaka test` run to do: flags, help text, engine names | `testArgSpec`, `parseTestEngines`, `TestOptions`, `Report` |
| `test_selection.mdk` | Which doctests, properties and tests of a target one run selects: `--filter`, the phases asked for, the pins' seeds and case counts | `loadTargetPins`, `propRequestsFor`, `runsTests` |
| `test_seed.mdk` | The one seed of a run, and how a failed or aborted run reports it | `initTestSeed`, `armAbortReport` |
| `test_gate.mdk` | How a target is judged before its tests run: its trust, the refusal text | `gateRefusal`, `TestReportError` |
| `test_trees.mdk` | The prelude, graph and elaborated trees a run prepares, and the gate verdict read off the same elaboration | `prepareMulti`, `singleFileGate`, `ProgramTrees` |
| `test_doctests.mdk` | The doctest phase: the engine a batch runs on, and how the interpreter renders an example | `runChosenOn`, `doctestReport`, `exampleEnv` |
| `test_props.mdk` | The property phase: planning, custom `Arbitrary` bridges, the compiled engines' rows | `propsReportPinned`, `planProps` |
| `test_decls.mdk` | The `test "…"` phase: declarations with their lines, each engine's results, the refusal of an extern the interpreter lacks | `testDeclsReportPinned`, `rootTestsOf` |
| `test_worker.mdk` | The interpreter child, which evaluates properties, `test` bodies and doctest examples: the parent that supervises it and the child's own body | `evalWorkerFor`, `interpretedDoctests`, `runEvalWorker` |
| `test_report.mdk` | The graded rows of a run and the human report printed from them | `GradedReport`, `Tally`, `printTotalLine` |
| `test_json.mdk` | The `--json` envelope of one file | `cliGradedTestReportJson` |
| `test_walk.mdk` | A directory run: each child's argv and environment, and how its result is read | `testFilesGo`, `checkTestMdkRoster` |
| `test_runner.mdk` | The `test "…"` declaration runner returning an `Expectation` value | test rows |
| `doctest.mdk` | Doctest extraction and running | `ExResult` |
| `native_doctest.mdk` | The native doctest engine: compile the module plus examples, run, report | native engine |
| `native_test_decls.mdk` | The native engine for `test "…"` declarations (`medaka test --native`); named to avoid the `_test.mdk` sibling suffix | `runNativeTests` |
| `native_props.mdk` | The native property runner: one probe per target | native engine |
| `native_probe.mdk` | One probe build for all the native arms of a file, run once per arm, with per-arm fallbacks | `runMergedNativeArms` |
| `probe_transcript.mdk` | The sentinel-delimited stdout format both native engines read back | transcript format |
| `probe_watch.mdk` | One test program started under the limit `--timeout` sets on each of its tests | `runWatched` |
| `prop_plan.mdk` | Engine-neutral property planning: parameter types, constructors, shrink order | plan layer |
| `prop_helpers.mdk` | Typed bridge bindings for custom `Arbitrary` parameters | bridge bindings |
| `prop_runner.mdk` | The interpreted property runner: generate, check, shrink | `PropResult` |
| `eval_props.mdk` | Nonce-framed rows between `test_worker` and the isolated property worker | worker protocol |
| `test_pins.mdk` | The typed known-red ledger schema and parser | `medaka-test-pins.toml` |
| `test_pins_io.mdk` | The filesystem context for that ledger | project pin lookup |
| `test_pins_report.mdk` | Verdict grading of raw runner outcomes against the ledger | pin verdicts |
| `gate_cmd.mdk` | `medaka gate`: its help text, `list`, and the choice of the subcommand | `runGateCmd` |
| `gate_answer.mdk` | What every `medaka gate` subcommand shares: the registry's path, the wording of a bad argument, the one exit | `emit` |
| `gate_run.mdk` | `gate run`: each gate in a scratch directory under a timeout, and the report | run loop |
| `gate_oracles.mdk` | The oracle binaries gates read, and the refusal of a stale one | `staleRefusal` |
| `gate_verify.mdk` | `gate verify`: the registry against the tree, class by class | violation classes |
| `gate_grading.mdk` | Whether a native gate reads the exit code of every process it starts, judged from its text | `gradeViolations` |
| `gate_inputs.mdk` | What a gate can be seen to read, compared with its row's `sources` and `corpus` | input clause |
| `gate_explain.mdk` | `gate explain`: the rows a changed path selects | path matching |
| `gate_reach.mdk` | `gate reach`: the projects whose gates a set of changed paths calls for | project closure |
| `gate_ci.mdk` | `gate ci`: ci.yml's generated regions | matrix splice |
| `gate_balance.mdk` | `gate balance` and `gate budget`: argv and files around `gate_pack` | shard placement |
| `gate_registry.mdk` | The `test/gates.toml` schema, reader, selector language and renderers | registry reader |
| `gate_cost.mdk` | The reader for `test/gate_cost_baseline.json` | cost baseline |
| `gate_pack.mdk` | The gate scheduler: bin packing and the budget governor | `balance`, `budget` |
| `interface_cmd.mdk` | `medaka interface`: write, show and verify the prelude interface file and every other stdlib module's, named or by `--stdlib` (the module list is `driver.interface_files.stdlibModulePaths`) | interface verbs |

The emission of a program in units, which `emitter_cmd.mdk` starts:

| Module | Owns | Entry points |
|---|---|---|
| `emit_units.mdk` | Emits a whole program a module at a time, each unit lowered against what the modules it sees hand on | `emitUnits` |
| `unit_store.mdk` | The store of emitted units: its directory and compiler, the files it holds for a unit, the seal a text is read back through | `UnitStore`, `unitStoreOfEnv`, `storedFiles` |
| `unit_run.mdk` | What every unit of one emission is emitted against, where the emission stands, and which modules each unit sees | `UnitRun`, `UnitState`, `visibleTo` |
| `unit_emit.mdk` | One unit taken from its declarations to its files | `lowerOne` |
| `unit_lowering.mdk` | One unit lowered: what of it is handed on, what it keeps, what it read | `Lowering`, `lowering` |
| `unit_out.mdk` | What a unit hands on, and what it keeps for its test sibling | `UnitOut`, `Kept` |
| `unit_told.mdk` | The digests a unit tells for the keys of the units that see it: one a name, and one over the rest | `Handed`, `restDigest` |
| `unit_read_keys.mdk` | The names those digests are told and read under | `functionRead`, `isShared` |
| `unit_reads.mdk` | What one lowering read, and the check that it read nothing else | `readsOf`, `readCheck` |
| `program_names.mdk` | The names a Core program holds, for those reads | `namesRead`, `typesNamed` |
| `unit_keys.mdk` | The key the store holds a unit under, and the units it holds | `weakKey`, `strongKey`, `heldKey` |
| `unit_workers.mdk` | The units of a run lowered in several processes | `fillStore` |
| `program_record.mdk` | The record a finished emission leaves for a later run to plan from | `ProgramRecord`, `saveRecord` |
| `unit_bodies.mdk` | Which modules an emission holds the bodies of | `bodiesWanted` |
| `part_plan.mdk` | Whether a program can be emitted from its record and the few units that changed | `PartPlan`, `partPlanOf` |
| `part_emit.mdk` | That emission | `emitPart`, `attemptPart` |
| `emit_again.mdk` | An emission run again with every body | `againWithBodies`, `againUnserved` |

`lint_fix.mdk` applies the span edits of `Fix` values in passes of at most eight, keeping the
non-overlapping subset that the applicability limit allows, and writes nothing when a pass's output
does not parse. `fixSource` in `tools/lint.mdk` runs that loop over the rules that emit edits, then
the decl-rewrite adapter for the rest.

A `<name>_verb.mdk` module reads one verb's argv, calls the tool and prints the answer with its exit code;
the tool itself holds no argv and no exit.

## Writing a walking rule
A rule built with `mkVisitorRule` returns its visitors once per file from the same inputs a `WholeFile` check gets, and computes any per-file state there. `OnAnyExpr f` is called on every expression node whatever its kind; the detector-based rules (`exprRuleVisitors` in `lint_shared.mdk`) use it. `OnExpr kinds f` is called on every expression node whose `frontend.ast_walk.ExprKind` is listed, in every body `declBodies` names: function clauses, `impl` methods, interface defaults, tests, props and top-level let-group clauses. `OnDecl f` is called on every top-level declaration. Each call gets a `Ctx`: the body owner's name and parameter patterns, whether the body is a test or prop, the parent node's kind, and the nearest enclosing `ELoc` span. `lintProgramFacts` runs one walk for every visitor rule of the file and emits findings rule by rule in registry order. A rule that reads no expressions, such as dead-code or the comment rules, stays a `WholeFile` check built with `mkRule`. `Ctx` and `Visitor` live in `lint_core.mdk` because rule modules may not import `lint_walk.mdk`.

Two further shapes cover the rules that are not a per-node check. A rule that reports a pattern's outermost node and then consumes it (`rule-concat-to-interp`, `rule-orelse-staircase`, `rule-bind-chain-to-do`) is an `OnDecl` visitor over `declHeadHits` in `lint_shared.mdk`: the rule supplies only a `pick` function, and the descent is the shared `collectHeads` over `ast_walk.childExprs`. A decl-rewrite fixer uses `exprRuleFix` (bottom-up from a node-local detector); a span-edit fixer builds its edit with `replaceFix` over the node's span, and the driver in `tools/lint.mdk` applies the edits. A rule module holds no traversal of its own. `Ctx.ctxDeclLoc` is the declaration's start line; a rule reports a finding about the visited expression at `nodeLoc ctx e` (the node's own extent, else `ctxSpan`) and one about a sub-node it holds at `subNodeLoc fallback e`; `exprLoc ctx` is the same question with the declaration as the last resort. A `lint-disable-next-line` directive on the line above a declaration covers every line of it (`collectDirectivesIn`, `DScopeSpan`), so a finding located inside the declaration is still silenced by it, and so is one by a directive on the line above the finding.

## Laws that bind it
- **A1** — `tools` may import any lower layer; only `driver` and `entries` import `tools`.
- **A3** — `printer_comments.mdk`, `printer_decl.mdk`, `printer_pieces.mdk`, `printer_spans.mdk`, `repl.mdk`, `prop_runner.mdk`, `lsp_documents.mdk`, `lsp_harness.mdk`, `probe_transcript.mdk`, `test_trees.mdk`, `refindex_prelude.mdk`, `lint_cmd.mdk`, `lint_settings.mdk` and `target_parse.mdk` hold module-level cells; `cells.golden` counts them.
- **A5** — `check.mdk` and the lint tier report diagnostics as data.
- **A7** — `target_parse.mdk` is the compute-once memo for `medaka test`.

## Boundaries and checks
- `test/arch_boundaries_test.mdk`, `test/arch_goldens/layering.golden`, `cells.golden`.
- The pre-commit hook (`.githooks/pre-commit`): format, lint rules and snapshot check over staged `.mdk`. The hook and `test/diff_compiler_lint_baseline.sh` run plain `medaka lint`, whose strictness for this repository is `medaka-lint.toml`: internal-scope rules on, `gated` rules at zero, `baselined` rules at their rows, whatever a project's manifest says. Both add `--deny` for the cross-file rules.
- `test/gates.toml` and `medaka gate verify`: the registry these modules read.
- Module tests are `*_test.mdk` siblings.

## Where the design lives
- `docs/ops/CLI-CONFORMANCE.md`, `docs/ops/MCP.md`, `docs/design/TYPE-AWARE-LINT-DESIGN.md`.
- `ARCHITECTURE.md` section 3: one file per tool over memoized entries (#4141).

## Traps
- `[P-TEST-SIBLING]` — a compiler-internal test is a `foo_test.mdk` sibling.
- `[W-MODULE-BLIND]` — a module outside every entry's import closure is invisible to `make medaka`; name it in the Makefile `test:` target.
- `[H-FMT]`, `[H-LINT]` — the hook runs fmt and lint over staged `.mdk`.
- `[T-PERRUN-COMMENTS]` — diff `fmt --write` output on comment-bearing record decls.
- `[W-SHARD-DERIVED]` — `shard` in `test/gates.toml` comes from `medaka gate balance`.
