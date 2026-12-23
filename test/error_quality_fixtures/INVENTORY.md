# INVENTORY — error-quality corpus baseline

**Status:** LIVE. One row per gated fixture in test/error_quality_fixtures.

> **2026-10-05:** every message was re-worded to the copy standard in
> `compiler/ERROR-QUALITY.md` § 0 (lowercase heads, backticked code, one remedy, no
> em-dashes). The **Message** excerpts below predate that sweep; the `.out` goldens
> beside each fixture are the current text. The **Observation** column still holds.

One row per fixture. **Message** is a 1-line excerpt of the current stderr (or
stdout warning) captured in the `.out` golden. **Observation** is a *neutral*
note about the message as-is — NOT a grade. Captured against `./medaka` built
from this branch (base `359c870a`). Exit code in parentheses after the stage.

> ⚠️ See "**Notable / plausible-input problems**" and "**Crashes on plausible
> input**" at the bottom before reading the table.

## lex/ (`medaka check`)

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `unterminated_string` (1) | forgot closing `"` | `Unterminated string literal` | Clear; **no location/caret** |
| `unterminated_char` (1) | wrote `'a` not `'a'` | `…:2:15: Parse error` | Has location but generic "Parse error"; doesn't name the char literal |
| `unterminated_block_comment` (1) | `{-` never closed | `Unterminated block comment` | Clear; **no location** |
| `bad_escape` (1) | `"\q"` invalid escape | `lexing: empty token` | **Cryptic**: leaks internal "empty token"; no location; doesn't mention the escape |

## parse/ (`medaka check`)

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `if_missing_then` | `if` with no `then` | `…:2:0: Parse error` | Generic; location points at line start, not the `if` |
| `unclosed_paren` | missing `)` | `…:2:15: Parse error` | Generic; no "unclosed (" hint; points past EOF |
| `trailing_operator` | line ends with `+` | `…:2:0: Parse error` | Generic; no operator/column detail |
| `lambda_missing_arrow` | `inc = x x + 1` (meant `x =>`) | `…:1:6: Unbound variable: x` | **Misleading**: parses as application `x x`, reported as resolve error, not "missing `=>`" |
| `else_let_block` | `else let x = …` newline body | `inline 'let' requires 'in' (e.g. 'else let x = e in body'); …` | **Excellent**: names the rule and shows the fix |
| `missing_comma_list` | `[1 2 3]` | `…:1:23: No impl of Num for (Int -> Int -> Int)` | **Very misleading**: parses `1 2 3` as application, surfaces a Num type error for a missing comma |
| `reserved_word_binding` | `match = 5` | `…:2:0: Parse error` | Generic; doesn't say "match is a keyword" |

## resolve/ (`medaka check`)

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `unbound_variable` | undefined `total` | `…:1:23: Unbound variable: total` | Clear, located, caret |
| `typo_println` | `printline` for `println` | `…:1:7: Unbound variable: printline` | Clear but **no "did you mean" suggestion** for near-miss typo |
| `typo_local_var` | `cont` for `count` | `…:3:18: Unbound variable: cont` | Same — no suggestion despite an in-scope near-match |
| `clause_arity_mismatch` | second clause of `sum` takes one parameter, the first two | `…:3:0: the clauses of `sum` must take the same number of parameters, but the first takes 2 and this one takes 1` | Located at the differing clause, names both counts; no suggestion |
| `unbound_constructor` | `Yellow` not a variant | `…:2:22: Unbound variable: Yellow` | Says "variable" for a **constructor**; no "unknown constructor" wording |
| `unbound_type_in_sig` | `Strng` in a signature | `<unknown location>: Unknown type: Strng` | **No location** ("<unknown location>"); message otherwise clear |
| `unknown_module` | `import collections.HashMap` | `…:1:0: unknown module: collections — available modules: array, async, …, validation` | **Updated (2026-07-04):** now located + names every importable module as a concrete direction (no near-typo match to single out, so still no "did you mean") |
| `import_unknown_name` | `import list.flatten` (no such name) | *(no output)* | ⚠️ **Silent failure**: exit 1 with **empty stderr and stdout** |
| `forgot_import` | used `fromList` w/o import | `…:1:23: Unbound variable: fromList. (Did you forget to 'import array.{fromList}', … or 'import vector.{fromList}'?)` | Names all seven stdlib modules that export `fromList`, sorted by id; long, but each alternative is a working import |
| `forgot_stdlib_import` | used `reverse` with nothing imported | `…:3:16: Unbound variable: reverse. (Did you forget to 'import array.{reverse}', 'import list.{reverse}' or 'import string.{reverse}'?)` | The exact stdlib export wins over the edit-distance guess (`traverse`) |
| `typo_not_exported` | `revrse` for `reverse`, nothing imported | `…:3:16: Unbound variable: revrse` | No stdlib module exports it and no in-scope name is close enough: no hint |
| `placeholder_left` | `filter (_ > 1) xs` | `` …:1:24: unbound variable `_`: `_` stands only for the missing right operand of an operator section, as in `(2 * _)`; … `` | Says where the placeholder may stand and what to write for a left operand |
| `foreign_while` | `while c` loop | `` …:2:2: Unbound variable: while. Medaka has no `while`; write a recursive function `` | Names what Medaka writes instead |
| `import_missing_export_typo` | `import map.{Map, delet}` | `…:1:17: Module 'map' has no exported name 'delet'. Did you mean 'delete'` | Did-you-mean over the module's exports; `--json` carries `help` + `fix` |
| `unbound_but_exported_by_import` (added 2026-07-04) | `import list` then bare `reverse` (needs `import list.{reverse}`) | `…:3:16: Unbound variable: reverse — 'reverse' is exported by 'list'; import it with 'import list.{reverse}'` | **Excellent**: names the exporting module and the exact fixed import line; `--json` carries `R-UNBOUND` + a real span, but a second `T-UNBOUND` diagnostic echoes the same fact at the same span (cascade) |

## typecheck/ (`medaka check`)

**Updated (2026-07-04, base `295f263b`):** 6 fixtures below were reframed by
the Batch-B actionable-fix work — see `GRADING.md`'s "post-Batch-B" section
for the full re-score. Rows updated: `apply_non_function`,
`if_branch_mismatch`, `list_heterogeneous`, `cons_type_mismatch`,
`wrong_arg_type_in_map` (help-only hint appended / reframed), and
`arg_order_swapped` (collapsed to one diagnostic + a real machine `fix`).
**🚫 The `arg_order_swapped` half of that has since been REVERTED** — the
swapped-argument hint was deleted (issue 1147) because it only ever fired on
literal arguments; the fixture is back to two diagnostics. Its row below is
current; `GRADING.md`'s post-Batch-B score for it is retracted there.

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `type_mismatch_int_string` | pass String to Int fn | `…:3:34: Type mismatch: Int vs String` | Clear, located, caret |
| `arg_order_swapped` | swapped args | `…:3:24: Type mismatch: Int vs String` + `…:3:22: Type mismatch: Int literal vs String` | Two diagnostics, each correctly located on its own argument. The swap hint that once collapsed these into one message + machine `fix` was deleted (issue 1147) — it only fired on literal arguments, so the same mistake spelled with variables never got it |
| `too_few_args` | `add 1 + 10` (forgot arg) | `…:3:31: No impl of Num for (Int -> Int)` | **Cryptic**: the "forgot an arg" is reported as a Num-instance failure on a function type |
| `too_many_args` | `inc 1 2` | `…:3:29: 'inc' takes 1 argument(s) but is applied to 2.` | Reframed (Tier-3): names the actual counts, no raw tyvar |
| `float_where_int` | `factorial 3.5` | `…:3:33: Type mismatch: Int vs Float` | Clear |
| `if_branch_mismatch` | `then "pos" else 0` | `…:2:38: if branches have different types: Int vs String — both branches must have the same type; change the else branch to Int, or the then branch to String.` | Reframed (Tier-3) + help hint appended this session: names the actual structural shape and offers two concrete directions |
| `list_heterogeneous` | `[1,2,"three",4]` | `…:1:38: list elements have different types: Int vs String — all elements must have the same type; convert the String element, or make the list hold String.` | Reframed + help hint: names the structural shape, offers two concrete directions |
| `annotation_mismatch` | `x : Int = "…"` | `…:2:15: Type mismatch: Int vs String` | Clear |
| `apply_non_function` | call an Int | `…:3:20: This expression has type Int, which is not a function, so it cannot be applied to an argument. — 'n' is a value, not a function; remove the argument, or call a function here.` | Reframed (Tier-3) + help hint appended this session: no more raw `a -> b`, names the "not a function" fact and a concrete direction |
| `cons_type_mismatch` | `1 :: ["a","b"]` | `…:1:23: cons (::) type mismatch: head is Int but the list holds String — the head's type must match the list's elements; change the head to String, or use a list of Int.` | Reframed + help hint: names the operator and which side (head vs list) is wrong |
| `return_type_mismatch` | body String, sig Int | `…:2:15: Type mismatch: String vs Int` | Clear |
| `record_missing_field` | omit `age` | `…:4:23: Missing field age in construction of record Person` | **Excellent**: names field + record |
| `record_wrong_field` | `p.aeg` typo | `…:6:17: Field aeg does not belong to record Person` | **Excellent**: names field + record; no suggestion |
| `missing_instance` | `Red == Green`, no `deriving Eq` | `…:2:30: No impl of Eq for Color — add 'deriving Eq' to the 'Color' type, or write an 'impl Eq Color'.` | **Updated (2026-07-04):** now a located diagnostic (fixed in an earlier session) that also names the concrete fix — derive it, or write an impl |
| `missing_constraint` | body uses `==`, sig lacks `Eq a =>` | *(no output)* | ⚠️ **Accepts it** (exit 0): signature missing the constraint is not rejected |
| `ambiguous_return` | `length []` | *(no output)* | Accepts (exit 0): defaulting resolves it; not actually ambiguous here |
| `tuple_arity_mismatch` | pass 2-tuple to 3-tuple fn | `…:3:32: Type mismatch: (Int, Int, Int) vs (a, b)` | Clear-ish; shows the shapes |
| `wrong_arg_type_in_map` | `map f "hello"` | `…:1:46: 'map' expects a container (like List or Array) here, but got String — pass a List or Array; to work over a string's characters, convert it with \`string.toChars\` first.` | **Fixed**: no more raw `a b` tyvar leak; names `map`'s actual expectation and offers two concrete directions |
| `bool_where_int` | `5 + True` | `…:1:27: No impl of Num for Bool` | Reasonable; Num-instance framing |
| `do_bind_scalar_result` | `x <- b` (`b : Bool`) inside a `Result` `do` block | `…:10:9: this \`do\` block needs a Thenable value here (like \`Option\` or \`Result\`), but got Bool. If Bool isn't itself monadic, use 'let' instead of '<-' to bind it.` | **Fixed (#894):** `x <- b` lowers to `andThen b (...)` and used to hit the `map`-flavored container reframe verbatim ("expects a container (like List or Array) ... Pass a List or Array, or convert the Bool to one first"), actively wrong advice inside a `do` block. Now names the actual shape (`Thenable`) and suggests `let` instead of `<-`; the plain container-HOF message (`map`/`filter`/…) is untouched — see `wrong_arg_type_in_map` above and an explicit non-`do` call to `andThen`, both still List/Array-flavored |
| `do_bind_nested_explicit_andthen` | `x <- andThen badBool (y => Ok 1)` — the user's OWN explicit `andThen` call, nested inside a do-bind's scrutinee | `…:15:15: 'andThen' expects a container (like List or Array) here, but got Bool. Pass a List or Array, or convert the Bool to one first.` | **Regression pin (#894 review finding 1):** the first cut of the `do_bind_scalar_result` fix detected a do-lowered bind by callee-NAME (`andThen`) plus an ambient "inside a `do`-lowered chain" flag — which also lit up on THIS call, a user's own explicit `andThen`, even though there's no `<-` binding `badBool` directly and the `let`-instead-of-`<-` advice makes no sense here. Fixed by detecting the do-lowered callee by AST IDENTITY instead (`lowerDo`'s `callAndThen` tags only the node it itself builds), so this keeps the original List/Array message |
| `do_bind_after_nested_do` | `x <- badBool` (`Bool`) as a LATER statement, after an EARLIER statement containing an inline nested `do` block | `…:17:7: this \`do\` block needs a Thenable value here (like \`Option\` or \`Result\`), but got Bool. If Bool isn't itself monadic, use 'let' instead of '<-' to bind it.` | **Regression pin, as originally reported (#894 review finding 2).** The do-bind detector is AST-identity-based post finding-1's fix, so this exact repro now passes independent of the do-origin context — see `do_not_thenable_after_nested_do` below for a fixture that still isolates the underlying the do-origin context bug |
| `do_reported_once_per_region` | four bindings in which an `Int == Option` mismatch sits inside a `do` over `Option`, with and without a nested `do` and a `defer` block | the first mismatch in a `do` region gets the `Thenable` message; later mismatches in the same region get the plain `type mismatch: Int vs Option a`; a nested `do` reports on its own | **Regression pin for the once-per-region report state (`DoCtx.doReported`).** If the flag is ignored, `5:10` becomes a second `Thenable` report at `3:7` and four other sites move. Baseline captured from the pre-sprint binary; head agrees |
| `do_not_thenable_after_nested_do` | a bare non-monadic trailing statement (`True`), after an EARLIER inline nested `do` block, in an otherwise `Result`-shaped chain | `…:15:7: \`do\` requires a Thenable impl (e.g. \`Option\`/\`Result\`). For IO sequencing use a bare indented block, not \`do\`` | **Regression pin, isolating #894 review finding 2's actual mechanism:** `infer env (EDoOrigin l e)` (compiler/types/typecheck.mdk) used to hard-reset the do-origin context to `None` on the way out instead of restoring the previous value, so an earlier inline nested `do` in the SAME chain silently cleared the flag for every later statement — defeating the UNRELATED `T-DO-NOT-MONAD` tailoring (`typeMismatchReportRest`/`typeMismatchInDo`), which is gated purely on that flag and reached through the generic unify path, not the do-bind detector above. Fixed by save/restore |
| `defer_over_option` | `defer` chain bound at `Option` (a `Thenable`, not a `DeferredThenable`) | `…:5:7: \`defer\` needs a value whose type implements \`DeferredThenable\`, such as \`Async\`; for \`Option\`, \`Result\` or \`List\` use \`do\` instead` + a second `…:4:4: type mismatch: Option vs a e` | Names the missing interface and the fix; the second diagnostic repeats the same cause |

## exhaust/ (`medaka check`)

**Updated (2026-07-04):** all 4 `nonexhaustive_*` rows below now name the
exact uncovered pattern **and** embed a ready-to-paste arm as the fix hint
(`— add 'None => …' arm, or a '_' wildcard arm to catch the rest.`).

**Updated (2026-07-04, later same day):** the warning text now also carries a
real `file:L:C:` prefix + source-line caret, same shape as an error (e.g.
`test/error_quality_fixtures/exhaust/nonexhaustive_option.mdk:3:12: non-exhaustive
match of 'Option' — …` with a `  |` / caret block underneath) — the CLI text
is no longer bare `Warning: …`. All 4 fixtures are now perfect 14/14 grades.

**Updated (2026-07-04, later still):** `redundant_arm` now also produces a
diagnostic — a located, coded `W-UNREACHABLE-ARM` warning naming the
redundancy (`…:4:12: unreachable match arm — this pattern is already covered
by an earlier arm`, with `--json` carrying `code`/`kind`/a real span). Scored
**13/14** in `GRADING.md` (was 4 — a silent accept); the whole `exhaust/`
stage is now at 13.80/14, the strongest in the corpus.

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `nonexhaustive_option` | match only `Some` | `…:3:12: non-exhaustive match of 'Option' — missing case: 'None' — add a 'None => …' arm, or a '_' wildcard arm to catch the rest.` | Located (`file:L:C:` + caret) and names the missing case + embeds the literal arm to add; exit 0 on stdout |
| `nonexhaustive_bool` | match only `True` | *(same shape, `:3:14:`, `'False => …'`)* | Same — located, names `False`, embeds the arm |
| `nonexhaustive_list` | match only `x::rest` | *(same shape, `:3:15:`, `'[] => …'`)* | Same — located, names `[]`, embeds the arm |
| `nonexhaustive_custom` | miss `Triangle` | *(same shape, `:5:14:`, `'Triangle _ => …'`)* | Same — located, names `Triangle _`, embeds the arm |
| `redundant_arm` | wildcard before literal | `…:4:12: unreachable match arm — this pattern is already covered by an earlier arm` | Located (`file:L:C:` + caret), correctly identifies the unreachable `0` arm and names the mechanism; `--json` has `code`/`kind`/real span but no `fix`/removal hint — doesn't spell out "delete this arm" |

## effect/ (`medaka check`)

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `io_not_annotated` | `<IO>` missing from sig | `…:2:20: Effectful value used where <> is allowed, but it performs <IO>` | Clear and located; good |
| `effect_missing_in_row` | `<Stdout>` but does `<IO>` | `…:2:21: Effectful value used where <Stdout> is allowed, but it performs <IO>` | Clear; names both rows |
| `pure_fn_does_io` | println in a pure fn | `…:4:6: Effectful value used where <> is allowed, but it performs <IO>` | Clear |

## eval/ (`medaka run`)

**Updated (2026-07-04, base `37e7ab0d1`):** `medaka run` runtime errors are now
**located + coded**: `file:L:C: runtime error [E-*]: <message>`, and
`medaka run --json` emits the same envelope as `check --json`
(`code`/`kind`/`range`/`message`/`severity`/`source`, no `fix`). All 6 rows
below reflect the new output; the `panic`-unbound-at-`run` bug noted
previously is long fixed (the user's own panic message now surfaces as
`[E-PANIC]`).

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `division_by_zero` | `10 / 0` | `:3:23: runtime error [E-DIV-ZERO]: division by zero` | Located (caret on the zero divisor); JSON has `code`/`kind`/`range`, no `fix` |
| `modulo_by_zero` | `17 % 0` | `:3:23: runtime error [E-MOD-ZERO]: modulo by zero` | Located (caret on the zero modulus); JSON same shape, no `fix` |
| `list_index_oob` | `xs.[10]` | `:3:22: runtime error [E-INDEX-OOB]: index 10 out of bounds` | Located (caret on the `10` index literal); no list length in message; JSON no `fix` |
| `runtime_nonexhaustive` | match with no arm | `:1:29: runtime error [E-NONEXHAUSTIVE-MATCH]: non-exhaustive match` | Located (caret on the scrutinee); no missing-arm value named; JSON no `fix` |
| `explicit_panic` | `panic "user not found"` | `:2:37: runtime error [E-PANIC]: user not found` | Located (caret on the panic message literal); user's message correctly surfaces; JSON no `fix` |
| `let_else_fail` | let-else with `panic` else | `:3:42: runtime error [E-PANIC]: empty list` | Located (caret on the panic message literal) via idiomatic let-else; JSON no `fix` |
| `main_not_value` (added 2026-07-04) | `main () = println "hi"` (should be `main = …`) | `:1:10: 'main' must be a value, not a function. Write 'main = …', not 'main () = …' or 'main x = …': a program starts by evaluating 'main', and nothing ever calls it` | `run` and `build` refuse a function `main` (and a program with no `main`) with this ONE located error, rc 1, `W-MAIN-SHAPE`; `check` warns. A zero-arg VALUE `main` of any `Display` type is printed, so `main = 1 + 2` prints `3` and is no longer a fixture here. See `test/check_json_fixtures/main_shape_arity.mdk` for the `check --json` coverage |

## build/ (`medaka build`)

| Fixture | Intended mistake | Message (excerpt) | Observation |
|---|---|---|---|
| `internal_extern_use` | `arrayGetUnsafe` outside stdlib | `` `arrayGetUnsafe` is an internal-only primitive … ; add a `medaka.toml` with `allow-internal = true` next to the file`` | Clear + actionable; **location is `:1:0`** (line 0), not the use site |
| `type_error_at_build` | `"x" + 1` | `error: emitter failed compiling … / No such file or directory` | ⚠️ **build does not surface the type error** `check` gives ("No impl of Num for String"); confusing emitter/file error instead |
| `main_takes_unit` | `main () = …` | `error: …:1:10: 'main' must be a value, not a function. …` | `build` now refuses this shape before the emitter runs, with one located error (rc 1), the same text `run` gives |

---

## Notable / plausible-input problems (top observations)

1. **`build/type_error_at_build`** — a plain type error (`"x" + 1`) under
   `medaka build` prints `emitter failed compiling … / No such file or
   directory` instead of the clean `No impl of Num for String` that `check`
   produces. `build` appears to skip the type-error guard and fail downstream.
2. ~~**`eval/explicit_panic` + `eval/let_else_fail`** — `panic` unbound at
   `run`~~ — **fixed**: both now report `[E-PANIC]: <the user's own message>`,
   located at the panic-message literal.
3. **`resolve/import_unknown_name`** — `import list.flatten` (name doesn't
   exist) exits 1 with **completely empty output** — a silent failure.
4. **`parse/missing_comma_list`** — `[1 2 3]` is parsed as function application
   and reported as `No impl of Num for (Int -> Int -> Int)`; nothing points at
   the missing comma.
5. **`exhaust/*`** — non-exhaustive match is a **stdout warning with exit 0**;
   as of 2026-07-04 it names the missing pattern, embeds a ready-to-paste arm,
   and carries a real `file:L:C:` + caret, so a real user is far less likely
   to miss it. `redundant_arm` now also produces a located, coded warning
   (`W-UNREACHABLE-ARM`) naming the redundant arm and why it's unreachable —
   it just stops short of suggesting the specific edit (remove/reorder).
6. **`typecheck` Num-framing** — ~~several structural mistakes (heterogeneous
   list, cons mismatch, if-branch mismatch, forgotten argument) surface as
   `No impl of Num for …` rather than describing the actual shape problem~~ —
   **fixed for `if_branch_mismatch`/`list_heterogeneous`/`cons_type_mismatch`/
   `too_many_args`/`apply_non_function`** (Tier-3 reframe, plus a help-only
   fix hint appended 2026-07-04 to the first four); `too_few_args` still
   surfaces as `No impl of Num for (Int -> Int)` — not yet reframed.
7. **`lex/bad_escape`** — an invalid string escape yields `lexing: empty token`,
   leaking an internal lexer state name with no location.
8. **Missing "did-you-mean"** — resolve typos (`printline`, `cont`) get no
   suggestion despite near matches in scope; several diagnostics
   (`unbound_type_in_sig`, lexer errors) still carry **no source location**
   (runtime/`eval` errors were fixed 2026-07-04 — see the `eval/` section
   above).
9. **New this session (2026-07-04): `resolve/unbound_but_exported_by_import`**
   — using a name that a bare `import list` doesn't bring into scope now
   names the exporting module and the exact `import list.{reverse}` fix,
   instead of a plain unbound-variable error.
10. **New this session: `eval/main_not_value`** — `main () = …`/`main x = …`
    under `medaka run` now emits one located, actionable error
    (`'main' must be a value, not a function. …`) instead of silently running
    nothing. `build/main_takes_unit` (the identical shape under `medaka build`)
    now gives the same error rather than `emitter failed compiling …`.
11. **Out-of-corpus beginner-facing wins this session** (not fully captured by
    a graded fixture — see `GRADING.md`'s "0.1.0 beginner-facing pass" section
    for the full writeup): native compiled div-by-zero/modulo-by-zero/
    nonexhaustive-match traps now abort with a coded message + nonzero exit
    instead of garbage/silent-SIGTRAP; parse errors are located (`file:L:C:` +
    caret) everywhere and carry beginner foreign-syntax hints (braces, `for`,
    `while`, `def`, `/* */`, `;`); bare `medaka check` no longer dumps ~120
    prelude schemes; resolve gained an import-module suggestion and a real
    location for a previously `1:0`-only unbound-var case.

## ⚠️ Crashes on plausible input

**None found.** No fixture produced a segfault, uncaught host-language
exception, or assertion failure. The closest to a hard fault is the
`build/*` "emitter failed compiling … / No such file or directory" pair
(problem #1/#2 above) — these are misleading/degraded diagnostics, not crashes.
