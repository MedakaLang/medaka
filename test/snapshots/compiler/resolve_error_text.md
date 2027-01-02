# META
source_lines=832
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_error_text.mdk - what a resolve error prints: its
-- message, its help, its code, and the notes that say what a name of another
-- language is here.

import support.diag_codes.{DiagCode(..)}
import string as S
import support.foreign_names.{
  foreignCtorAliases, foreignValueAliases, haskellCtorAliases,
  haskellTypeAliases, haskellValueAliases, lowerTypeHelp, suggestionNote
}
import frontend.ast.{locLine, Loc(..), Ns(..)}
import frontend.name_scope.{spellingNs}
import list.{take, unique}
import support.util.{
  contains, listLen, joinWith, lookupAssoc, reverseL, filterList, anyList,
  dedup, dedupBy, splitOnChar
}
import frontend.visibility.{TypeDeclKind(..)}
import frontend.import_qualifier.{moduleQualifier}
import frontend.resolve_builtins.{builtInEffects, builtinTypeNames}
import frontend.resolve_error.{
  AmbigDecl(..), ErrorContext(..), ModuleMember(..), ResError(..), OwnDecl(..),
  resErrorDidYouMean, resErrorName, mistakeOf, resErrorLoc, ContextPlace(..),
  locKey
}
import frontend.resolve_trust.{TrustClass(..)}

-- The help of an error that carries a suggestion: the did-you-mean, then the
-- advice that rides with it (the other language's name for it, or the import
-- that brings the suggested name into scope), or the imports that bind a name
-- another module exports.  `ppResError` states only what is wrong, so the
-- suggestion is written here once.  None for an error with no suggestion.
export
resErrorHelp : ResError -> Option String
resErrorHelp e = match resErrorDidYouMean e
  Some (bad, sug) =>
    let advice = resSuggestionAdvice (mistakeOf e) bad sug
    let separator = if advice == "" then " " else "; "
    let note =
      optionOr
        ""
        (map
          (separator ++ _)
          (suggestionNote (dottedBare bad) (dottedBare sug)))
    Some "did you mean `\{sug}`?\{advice}\{note}"
  None => resImportHelp e

-- The imports that would bind a name a module the file does not import
-- exports, for the errors that know of one.
resImportHelp : ResError -> Option String
resImportHelp (UnboundVariableExported n ms _) = importHelp [n] ms
resImportHelp (UnknownTypeExported n ms _) = importHelp [n] ms
resImportHelp (Repeated (first@(UnboundVariableExported n ms _)) others) =
  importHelp (n :: otherNames first others) ms
resImportHelp (Repeated (first@(UnknownTypeExported n ms _)) others) =
  importHelp (n :: otherNames first others) ms
resImportHelp (Repeated e _) = resImportHelp e
resImportHelp (Within (CalledElsewhere call) _) = Some call
resImportHelp (Within _ e) = resImportHelp e
resImportHelp (UnboundQualifier q ms _) = match filter isImportSpelling ms
  [] => None
  importable =>
    let choices = orChoices (map (m => backticked "import \{m}") importable)
    Some "add \{choices}, which binds the qualifier `\{q}`"
resImportHelp (UnboundVariableIsField n owner _) =
  Some
    "`\{n}` is a field of `\{owner}`, and a field is read from its record, as in `x.\{n}`"
resImportHelp (UnknownField _ help _) = help
resImportHelp (FieldNotInRecord _ _ help _) = help
resImportHelp (UnknownType "IO" _ None) =
  Some
    "`IO` is an effect, written in angle brackets before the result type, as in `String -> <IO> Unit`"
resImportHelp (UnknownEffect n _)
  | contains n builtinTypeNames =
    Some
      "`\{n}` is a type, and a type's arguments follow its name with a space, as in `List \{n}`"
  | n /= "Mut" && n /= "Panic" =
    Some "the built-in labels are \{joinWith ", " builtInEffects}"
resImportHelp (InterfaceAsType n iface _) =
  Some
    "`\{iface}` is an interface, not a type\{haskellNote n iface}: write a type variable and constrain it, as in `\{iface} a => …`"
resImportHelp (CtorTypeNotImported _ homes _) =
  match filter (isImportSpelling << fst) homes
    [] => None
    importable => Some "add \{orChoices (map ctorImport importable)}"
resImportHelp (PrivateNameElsewhere n _ ms _) =
  map
    (choices =>
      "it is exported by \{orChoices (map backticked (filter isImportSpelling ms))}: write \{choices}")
    (importChoices n ms)
resImportHelp _ = None

-- The imports of [names] from any one of the modules [ms].
importHelp : List String -> List String -> Option String
importHelp names ms =
  map
    (choices => "add \{choices}\{stringConcat (map preludeNameNote names)}")
    (importChoices (joinWith ", " names) ms)

-- The names that [others] report beside the one of [first].
otherNames : ResError -> List ResError -> List String
otherNames first others =
  dedup
    (filter (n => Some n /= resErrorName first) (filterMap resErrorName others))

-- The errors at the other places of the mistake that [e] reports.  Those that one import
-- answers have its help, so the edit of any one of them is the edit of all.
export
repeatsOf : ResError -> List (ResError, Option String)
repeatsOf (e@(Repeated first others)) =
  let shared = match first
    UnboundVariableExported _ _ _ | UnknownTypeExported _ _ _ => resErrorHelp e
    _ => None
  map (o => (o, orElse shared (resErrorHelp o))) others
repeatsOf _ = []

-- A resolve error as one text for a report that prints no caret block: the
-- message, then its help on a `help:` line of its own.
export
resErrorText : ResError -> String
resErrorText e = match resErrorHelp e
  Some h => "\{ppResError e}\n  help: \{h}"
  None => ppResError e

resSuggestionAdvice : ResError -> String -> String -> String
resSuggestionAdvice (UnboundVariableRenamed _ _ ms _) _ sug =
  let choices =
    if spellingNs sug == NsCtor || S.contains "." sug then
      moduleImportChoices ms
    else
      importChoices sug ms
  optionOr "" (map (" add " ++ _) choices)
resSuggestionAdvice (UnboundVariable _ _ _) bad sug = haskellNote bad sug
resSuggestionAdvice (UnknownConstructor _ _ _ _) bad sug = haskellNote bad sug
resSuggestionAdvice (UnknownType _ _ _) bad sug = haskellNote bad sug
resSuggestionAdvice (PrivateNameAccess _ _ _ _) bad sug = haskellNote bad sug
resSuggestionAdvice (UnknownInterface _ _) bad sug = haskellNote bad sug
resSuggestionAdvice _ _ _ = ""

-- [written]: the type [q] and its [member] as the program joins them.
typeAsQualifierText : String -> String -> String -> Bool -> String
typeAsQualifierText written q member inPattern =
  let what = if inPattern then "unknown constructor" else "unbound variable"
  "\{what} `\{written}`: `\{q}` is a type, not a module; write `\{member}` alone"

-- "`A` context" for one interface, "`A`, `B` context" for more.
contextPhrase : List String -> String
contextPhrase ifaces = "\{joinWith ", " (map (i => "`\{i}`") ifaces)} context"

-- The import that binds the constructors of type [t] of module [m].
ctorImport : (String, String) -> String
ctorImport (m, t) = "`import \{m}.{\{t}(..)}`"

renderBinderSet : List String -> String
renderBinderSet [] = "no names"
renderBinderSet xs = joinWith ", " (map (x => "`\{x}`") xs)

-- The bare suffix of a dotted alias-qualified spelling; `n` itself when there
-- is no dot (never reached in practice — this is only called once
-- `aliasAbstractCtorMod` has already matched a dotted key it minted itself).
export
dottedBare : String -> String
dottedBare n = snd (splitDotted n)

-- The alias and bare halves of a dotted alias-qualified spelling; `("", n)`
-- when there is no single dot.
splitDotted : String -> (String, String)
splitDotted n = match splitOnChar '.' n
  [a, bare] => (a, bare)
  _ => ("", n)

-- Added to the import answer for a name that another language also gives to a
-- prelude value: the modules that export the name may not hold the function
-- the writer has in mind.
preludeNameNote : String -> String
preludeNameNote n =
  match lookupAssoc n (haskellValueAliases ++ foreignValueAliases)
    Some sug =>
      "; or write `\{sug}`, the prelude's name for what other languages call `\{n}`"
    None => ""

-- Was `sug` produced by looking `bad` up in one of the Haskell alias
-- tables (as opposed to falling out of generic edit-distance search)?  Used by
-- `resErrorHelp` to decide whether to append the "(… is Haskell …)" note.
isHaskellAliasPair : String -> String -> Bool
isHaskellAliasPair bad sug =
  optStrEq (lookupAssoc bad haskellTypeAliases) sug
    || optStrEq (lookupAssoc bad haskellValueAliases) sug
    || optStrEq (lookupAssoc bad haskellCtorAliases) sug

optStrEq : Option String -> String -> Bool
optStrEq (Some x) sug = x == sug
optStrEq None _ = False

-- The CLI-text parenthetical appended after a did-you-mean hint when it came
-- from a curated alias, naming the Haskell spelling and the Medaka one.  A
-- Rust `Ordering` spelling names the type, since `Eq` alone reads as the
-- interface.  Empty string (no-op append) when the hint is a plain
-- edit-distance suggestion.
haskellNote : String -> String -> String
haskellNote bad sug =
  if isHaskellAliasPair bad sug then
    " (Haskell's `\{bad}` is `\{sug}` in Medaka)"
  else if optStrEq (lookupAssoc bad foreignCtorAliases) sug then
    " (Rust's `Ordering::\{bad}` is the `Ordering` constructor `\{sug}` in Medaka)"
  else
    ""

-- `_` in an expression is the missing right operand of a section and nothing
-- else: `(2 * _)` is a section, `(_ * 2)` is `_` applied as a name.
placeholderNote : String
placeholderNote =
  "`_` stands only for the missing right operand of an operator section, as in `(2 * _)`; for a missing left operand put the operator first, as in `(* 2)`, and anywhere else write a lambda, `x => ...`"

-- Another language's keyword, met as an unbound name because Medaka parses it
-- as an ordinary application (`while c` is `while` applied to `c`), mapped to
-- the note naming what Medaka writes instead.  It replaces the edit-distance
-- guess, which can only offer an unrelated name.
export
foreignKeywordNotes : List (String, String)
foreignKeywordNotes = [
  ("while", "Medaka has no `while`; write a recursive function"),
  (
    "return",
    "a body's value is its last expression, so drop `return`; inside a `do` block write `pure`",
  ),
  ("null", noNullNote),
  ("nil", noNullNote),
  (
    "undefined",
    "there is no undefined value; stop the program with `panic \"...\"`, or return an `Option`",
  ),
  ("try", noExceptionsNote),
  ("catch", noExceptionsNote),
  ("raise", raiseNote),
  ("throw", raiseNote),
  ("is", "compare with `==`, or take an `Option` apart with `match`"),
  ("console", "print a line with `println`"),
  ("printf", interpolationNote),
  ("sprintf", interpolationNote),
  ("format", interpolationNote),
  (
    "switch",
    "Medaka has no `switch`; write `match e` with indented `pattern => body` arms",
  ),
  (
    "new",
    "Medaka has no `new`; a value is built by its constructor, as in `Point 1 2`",
  ),
  ("self", "a method's value is a parameter of its own, as in `area s = ...`"),
  ("this", "a method's value is a parameter of its own, as in `area s = ...`"),
  (
    "await",
    "a call does its I/O where it stands and returns its result, so drop `await`; `import async.{await}` is for a started `Task`",
  ),
  (
    "assert",
    "stop the program on a failed check with `if not cond then panic \"...\"`, or write a `test`",
  ),
]

noNullNote : String
noNullNote =
  "Medaka has no null; a value that may be missing is an `Option`, `None` or `Some x`, and a container is tested with `isEmpty`"

noExceptionsNote : String
noExceptionsNote =
  "Medaka has no exceptions; a function that can fail returns a `Result`, and its caller matches on `Ok` and `Err`"

raiseNote : String
raiseNote =
  "Medaka has no exceptions; return `Err e` for a failure the caller handles, or stop the program with `panic \"...\"`"

interpolationNote : String
interpolationNote =
  "a value goes into a string by interpolation, as in `\"total: \\{n}\"`"

-- Collapse consecutive-or-not errors that render identically (same
-- resErrorCode + ppResError message + location).  This mainly hits a typo'd
-- type name reused in more than one position of the same signature (`f :
-- Strng -> Strng`): each occurrence is a genuine separate AST node, but with
-- no real location threaded here (decl-level checks pass `cur = None`,
-- loc-threading is a separate task) the reports are otherwise
-- indistinguishable noise — whereas two errors with the SAME message but
-- DIFFERENT real locations (e.g. the same unbound name used twice in one
-- line) are kept, since the location makes them distinguishable and each is
-- independently actionable. Order-preserving, first occurrence wins.
-- NOTE: keyed on `ppResError`/`resErrorCode` (exhaustive over every ResError
-- constructor), NOT `resErrorSexp`. (`resErrorSexp` is now itself total —
-- including an `InternalExternAccess` arm — but the human `ppResError` key is
-- kept here since it carries the actionable message text.)
-- #242: routed through the canonical O(n·log n) `support.util.dedupBy` (was a
-- private O(n²) `List`-as-a-set scan).  Same key string, same first-occurrence
-- order, so the emitted diagnostic list is unchanged.
export
dedupResErrors : List ResError -> List ResError
dedupResErrors es = dedupBy resErrorDedupKey es

resErrorDedupKey : ResError -> String
resErrorDedupKey e =
  "\{resErrorCode e}|\{ppResError e}|\{locKey (resErrorLoc e)}"

-- `` `import m.{n}` `` for each module exporting `n`, joined as alternatives:
-- "`import a.{n}`, `import b.{n}` or `import c.{n}`".
backticked : String -> String
backticked s = "`" ++ s ++ "`"

-- The imports of the modules [ms] whole, which bind their qualifiers.
moduleImportChoices : List String -> Option String
moduleImportChoices ms = match filter isImportSpelling ms
  [] => None
  importable => Some (orChoices (map (m => "`import \{m}`") importable))

-- None when no import can write any of the modules.
importChoices : String -> List String -> Option String
importChoices n ms = match filter isImportSpelling ms
  [] => None
  importable => Some (orChoices (map (m => "`import \{m}.{\{n}}`") importable))

-- Whether an import can write the module [m] by its id.  A module the loader
-- keyed by its file has a path there, which no import spells.
isImportSpelling : String -> Bool
isImportSpelling m = not (S.contains "/" m)

-- [e] with each module its remedy tells the reader to import from named by
-- [spellingOf] its id: the spelling an import of the project writes it with, which
-- for a module keyed by its file is not its id.  The module a message says holds or
-- lacks a name keeps its id, which tells two modules of one spelling apart.
export
spellImports : (String -> String) -> ResError -> ResError
spellImports spellingOf (UnboundVariableExported n ms l) =
  UnboundVariableExported n (map spellingOf ms) l
spellImports spellingOf (Within c e) = Within c (spellImports spellingOf e)
spellImports spellingOf (UnboundVariableRenamed n sug ms l) =
  UnboundVariableRenamed n sug (map spellingOf ms) l
spellImports spellingOf (UnknownTypeExported n ms l) =
  UnknownTypeExported n (map spellingOf ms) l
spellImports spellingOf (UnboundQualifier q ms e) =
  UnboundQualifier q (map spellingOf ms) e
spellImports spellingOf (Repeated e places) =
  Repeated (spellImports spellingOf e) places
spellImports spellingOf (PrivateNameElsewhere n m ms l) =
  PrivateNameElsewhere n m (map spellingOf ms) l
spellImports spellingOf (CtorTypeNotImported n homes l) =
  CtorTypeNotImported n (map ((m, t) => (spellingOf m, t)) homes) l
spellImports spellingOf (TypeOnlyCtor n t m l) =
  TypeOnlyCtor n t (spellingOf m) l
spellImports spellingOf (BareCtorImport n t homes l) =
  BareCtorImport n t (map ((m, d) => (m, spellingOf d)) homes) l
spellImports spellingOf (NoExportedConstructors n m l (Some (d, DeclData))) =
  NoExportedConstructors n m l (Some (spellingOf d, DeclData))
spellImports spellingOf (SettledConstructors n m d l) =
  SettledConstructors n m (spellingOf d) l
-- lint-disable-next-line rule-walker-wildcard
spellImports _ e = e

-- Remedies of which any one will do, as a phrase: `a`, `a or b`, `a, b or c`.
orChoices : List String -> String
orChoices choices = match reverseL choices
  [] => ""
  [only] => only
  lastChoice :: earlier =>
    "\{joinWith ", " (reverseL earlier)} or \{lastChoice}"

-- The remedy of an internal-extern error where the module stands: the manifest
-- key of its own project, or nothing to apply when it is a dependency's module.
internalRemedy : TrustClass -> String
internalRemedy TrustOwnProject =
  "add `allow-internal = true` to the project's `medaka.toml`"
internalRemedy TrustDependency =
  "a dependency's module is never allowed an internal primitive, whatever its own `medaka.toml` says"
internalRemedy TrustNoProject =
  "add a `medaka.toml` with `allow-internal = true` next to the file"
internalRemedy TrustWorkingDirectory =
  "add a `medaka.toml` with `allow-internal = true` to the working directory"
internalRemedy TrustNoFile =
  "a program text with no file is never allowed an internal primitive"
internalRemedy TrustHeld =
  "a program held to a policy or read for its manifest is never allowed one by its own `medaka.toml`"

-- The remedy every error about a `newtype`'s constructor ends on.
newtypeCtorRemedy : String
newtypeCtorRemedy =
  "a `newtype` constructor is always module-private; expose it with an accessor function"

-- The remedy for the constructors of type [t], declared in module [d] as a
-- [kind], that an import does not bind.
withheldCtorRemedy : TypeDeclKind -> String -> String -> String
withheldCtorRemedy DeclNewtype _ _ = newtypeCtorRemedy
withheldCtorRemedy DeclAbstractData t d =
  "`\{t}` is exported abstractly by `\{d}`; declare it a `public export data` in `\{d}`"
withheldCtorRemedy DeclAlias t d =
  "`\{t}` is a `type` alias declared in `\{d}` and has no constructors"
withheldCtorRemedy DeclData t d = "write `import \{d}.{\{t}(..)}`"

-- Human-readable message for a ResError.  A did-you-mean is not part of it: the
-- suggestion is the help, `resErrorHelp`.
-- Used by diagnostics.mdk to produce "error: <msg>" lines.  Loc-independent.
export
ppResError : ResError -> String
ppResError (UnboundVariable "_" _ _) =
  "unbound variable `_`: \{placeholderNote}"
ppResError (UnboundVariable n _ s) = match s
  Some _ => "unbound variable `\{n}`"
  None => match lookupAssoc n foreignKeywordNotes
    Some note => "unbound variable `\{n}`: \{note}"
    None => "unbound variable `\{n}`"
ppResError (Within InLibrary e) =
  optionOrElse (_ => ppResError e) (libraryError e)
ppResError (Within ColonPath (TypeAsQualifier q member inPattern _)) =
  typeAsQualifierText "\{q}::\{member}" q member inPattern
ppResError (Within _ e) = ppResError e
ppResError (TypeAsValue n inPattern _) =
  let what = if inPattern then "unknown constructor" else "unbound variable"
  let spelling = if n == "Unit" then "; its value is written `()`" else ""
  "\{what} `\{n}`: `\{n}` is a type, not a value\{spelling}"
ppResError (UnboundVariableExported n _ _) = "unbound variable `\{n}`"
ppResError (UnboundVariableRenamed n _ _ _) = "unbound variable `\{n}`"
ppResError (UnboundVariableIsModule n member _) =
  let advice = match member
    QualifiedMember name | ScopedMember name => "write `\{name}`"
    NoMember =>
      "a name of it is written `\{moduleQualifier n}.name`, or bound by `import \{n}.{name}`"
  "unbound variable `\{n}`: `\{n}` is an imported module, not a value; \{advice}"
ppResError (UnboundVariableIsField n _ _) = "unbound variable `\{n}`"
ppResError (UnboundVariableIsUnimportedModule n _ (ScopedMember name) _) =
  "unbound variable `\{n}`: `\{n}` is a module, not a value, and does not define `\{name}`; write `\{name}` alone"
ppResError (UnboundVariableIsUnimportedModule n _ (QualifiedMember name) _) =
  "unbound variable `\{n}`: `\{n}` is a module this file does not import; write `import \{n}` and `\{name}`, or `import \{n}.{\{dottedBare name}}` to bind the name alone"
ppResError (UnboundVariableIsUnimportedModule n ms NoMember _) =
  let valueNote = match ms
    [] => ""
    _ =>
      optionOr
        ""
        (map ("; for a value named `\{n}`, add " ++ _) (importChoices n ms))
  "unbound variable `\{n}`: `\{n}` is a module this file does not import; write `import \{n}` and `\{moduleQualifier n}.name`, or `import \{n}.{name}` to bind a name of it\{valueNote}"
ppResError (UnboundQualifiedElsewhere n a b _) =
  "unbound variable `\{n}`: the module that `\{a}` names does not define `\{b}`; write `\{b}` unqualified"
ppResError (UnboundQualifiedMember n m b _ _) =
  "unbound variable `\{n}`: module `\{m}` has no export `\{b}`"
ppResError (TypeAsQualifier q member inPattern _) =
  typeAsQualifierText "\{q}.\{member}" q member inPattern
ppResError (UnknownConstructor n _ _ _) = "unknown constructor `\{n}`"
ppResError (UnknownTypeExported n _ _) = "unknown type `\{n}`"
ppResError (UnboundQualifier _ _ e) = ppResError e
ppResError (e@(Repeated first _)) = "\{ppResError first}\{otherPlaces e}"
ppResError (UnknownType n _ _) = "unknown type `\{n}`"
ppResError (InterfaceAsType n _ _) = "unknown type `\{n}`"
ppResError (UnknownEffect n _) =
  if n == "Mut" || n == "Panic" then
    "unknown effect `\{n}`: the `Mut` and `Panic` purity labels were removed; delete the annotation"
  else
    "unknown effect `\{n}`"
ppResError (UnknownField n _ _) = "unknown field `\{n}`"
ppResError (FieldNotInRecord f r _ _) = "no field `\{f}` in `\{r}`"
ppResError (UpdateOfPositionalCtor c _) =
  "`\{c}` has no named fields, so `\{c} { … | … }` has nothing to update; to apply `\{c}` to an updated record, put the update in parentheses: `\{c} ({ … | … })`"
ppResError (PatternOfPositionalCtor c fields _) =
  let noun = if listLen fields == 1 then "field" else "fields"
  let names = joinWith ", " (map backticked fields)
  "unknown \{noun} \{names}: `\{c}` has no named fields; for a record inside `\{c}`, write that record's own pattern in parentheses, as in `\{c} (Point { x, y })`"
ppResError (DuplicateDefinition "built-in type" n _) =
  "`\{n}` is a built-in type; rename the declaration"
ppResError (DuplicateDefinition "built-in constructor" n _) =
  "`\{n}` is a built-in constructor; rename the constructor"
ppResError (DuplicateDefinition "prelude constructor" n _) =
  "`\{n}` is a prelude constructor, and a program's constructor cannot reuse its name; rename the constructor"
ppResError (DuplicateDefinition "prelude interface" n _) =
  "`\{n}` is a prelude interface, and a program's interface cannot share its name; rename the interface"
ppResError (DuplicateDefinition k n _) =
  "duplicate definition of `\{n}`; rename this \{k}"
ppResError (UnknownInterface n _) = "unknown interface `\{n}`"
ppResError (TypeAsInterface n _) =
  "`\{n}` is a type, not an interface: in a type, `=>` follows a constraint. To annotate a lambda's parameter, put the parameter in parentheses: `(x : T) => body`"
ppResError (MethodNotInInterface m i _) =
  "interface `\{i}` has no method `\{m}`"
ppResError (ExternWithBody n _) = "extern `\{n}` must not have a body"
ppResError (PrivateNameAccess n m _ _) = "module `\{m}` has no export `\{n}`"
ppResError (PrivateNameElsewhere n m _ _) = "module `\{m}` has no export `\{n}`"
ppResError (UnexportedName n m _) =
  "module `\{m}` has no export `\{n}`: `\{n}` is declared there without `export`; add `export` to its declaration to import it"
ppResError (PreludeNameMeant n sug m _) =
  "module `\{m}` has no export `\{n}`: it is `\{sug}` in Medaka, which is in the prelude and needs no import"
ppResError (PreludeNameImport n m _) =
  "module `\{m}` has no export `\{n}`: `\{n}` is in the prelude, so every module has it without an import; delete it from this import"
ppResError (NoExportedConstructors n m _ via) = match via
  Some (d, DeclData) =>
    "`\{n}` exports no constructors from module `\{m}`, which re-exports it without `(..)`; remove `(..)` or write `export import \{d}.{\{n}(..)}` in `\{m}`"
  Some (d, DeclAbstractData) if d == m =>
    "`\{n}` exports no constructors from module `\{m}`, which exports it abstractly; remove `(..)` or declare `\{n}` a `public export data` in `\{m}`"
  Some (d, DeclAlias) =>
    "`\{n}` exports no constructors from module `\{m}`: \{withheldCtorRemedy DeclAlias n d}; remove `(..)`"
  Some (d, kind) =>
    "`\{n}` exports no constructors from module `\{m}`: \{withheldCtorRemedy kind n d}, or remove `(..)`"
  None => "`\{n}` exports no constructors from module `\{m}`; remove `(..)`"
ppResError (NewtypeCtorNotExported n _m _) =
  "`\{n}` exports no constructors: \{newtypeCtorRemedy}"
ppResError (SettledConstructors n m d _) =
  "`\{n}` exports no constructors from module `\{m}`, whose own constructors hide them; remove `(..)`, or \{withheldCtorRemedy DeclData n d}"
ppResError (BareCtorImport n t (Some (m, d)) _) =
  "`\{n}` is a constructor of the type `\{t}` of `\{d}`, which `\{m}` does not export; \{withheldCtorRemedy DeclData t d}"
ppResError (BareCtorImport n t None _) =
  "`\{n}` is a constructor of `\{t}`; import it as `\{t}(..)`"
ppResError (TypeOnlyCtor n t m _) =
  "unknown constructor `\{n}`: importing the type `\{t}` without `(..)` binds none of its constructors; \{withheldCtorRemedy DeclData t m}"
ppResError (NewtypeCtorUnbound n _) =
  "unknown constructor `\{n}`: \{newtypeCtorRemedy}"
ppResError (AbstractCtorUnbound n m _) =
  "unknown constructor `\{n}`: \{withheldCtorRemedy DeclAbstractData (dottedBare n) m}"
ppResError (CtorTypeNotImported n _ _) = "unknown constructor `\{n}`"
ppResError (AbstractFieldUse n t m _) =
  "`\{n}` is a field of `\{t}`, which module `\{m}` exports abstractly; declare `\{t}` a `public export data` in `\{m}`"
ppResError (AbstractCtorImport n t m _) =
  "`\{n}` is a constructor of `\{t}`, which module `\{m}` exports abstractly; declare `\{t}` a `public export data` in `\{m}`"
ppResError (PrivilegedReexport n m _) =
  "module `\{m}` does not export `\{n}`, and its test sibling may import it but not re-export it; drop `\{n}` from this `export import` or import it without `export`"
ppResError (EffectLabelNoMembers n _m _) =
  "`\{n}` is an effect label, not a type, and has no constructors; remove `(..)`"
ppResError (UnknownModule n _) = "unknown module `\{n}`"
ppResError (AsPatternMisplaced _) =
  "an `@` as-pattern is only allowed in a binding position: a lambda parameter, a do-block bind or a match pattern"
ppResError (OrPatternMisplaced _) =
  "an or-pattern `(a | b)` is only allowed in a binding position: a lambda or function-clause parameter, a `let` left-hand side, a do-block bind or a match pattern"
ppResError (OrPatternBinders xs ys steer _) =
  "the alternatives of an or-pattern must bind the same names, but one binds \{renderBinderSet xs} and another binds \{renderBinderSet ys}"
    ++ (if steer then "; a match-arm guard uses `if`, not `|`" else "")
ppResError (NonRecursiveValueLet n _) =
  "`\{n}` is not in scope in its own binding; a line indented deeper than the `let` continues it, and a recursive function is `let rec \{n} = ...` with a lambda on the right"
ppResError (DuplicateBinding n _) =
  "clauses of `\{n}` must be contiguous; group its clauses and signature together"
ppResError (DuplicateValueBinding n _) =
  "duplicate definition of `\{n}`; rename or remove this one"
ppResError (ClauseArityMismatch n a b _) =
  "the clauses of `\{n}` must take the same number of parameters, but the first takes \{intToString a} and this one takes \{intToString b}"
ppResError (DuplicateSignature n _ (Some (Loc _ l _ _ _))) =
  "duplicate definition of `\{n}`, first defined at line \{intToString l}; rename or remove this one"
ppResError (DuplicateSignature n _ None) =
  "duplicate definition of `\{n}`, first defined earlier in this file; rename or remove this one"
ppResError (OrphanSignature n _ (Some _)) =
  "type signature for `\{n}` has no binding in this module"
ppResError (OrphanSignature n _ None) =
  "type signature for `\{n}` has no binding in this module; define `\{n}` or remove the signature"
ppResError (DefaultWithoutSignature n i _) =
  "interface `\{i}` gives `\{n}` a default body but no signature; an interface declares the type of each member: add `\{n} : <type>` above the default"
ppResError (DuplicateBinder k n _) =
  "`\{n}` is bound more than once in this \{k}; rename one occurrence"
-- `mods` holds one importing module per distinct declaration, so a module
-- whose imports bind the name to two of its declarations appears twice; so does
-- one beside another whose surface binds it to two (`repeatShared`).
-- In the single-module arm an alias of that import binds both declarations too,
-- so the remedy names each declaring module, not an alias.
-- Under a member alias the declared name is not [n], and one of several importing
-- modules may itself carry two declarations: the remedy then names each declaration by
-- its own module and name too.
ppResError (AmbiguousOccurrence n mods decls _) = match dedup mods
  [m] =>
    "ambiguous occurrence: `\{n}` is bound to \{intToString (listLen mods)} declarations imported from `\{m}`, which exports both; an alias of that import binds both, so \{declRemedy "import it from the module that declares the one you mean instead" (localMember n) decls}"
  distinct if listLen distinct < listLen mods
    || anyList (d => d.adName /= n) decls =>
    "ambiguous occurrence: `\{n}` is bound to \{joinWith " and to " (map (d => "`\{d.adName}` of `\{d.adModule}`") decls)}; \{declRemedy "import the one you mean under a name no other import binds" (++ " as <alias>") decls}"
  distinct =>
    "ambiguous occurrence: `\{n}` is exported by \{ambigModPhrase distinct}; import it from one of them under an alias with `import <mod>.{\{n} as <alias>}`"
-- Unlike a bare name, an alias cannot be the remedy: the alias is what binds
-- both declarations, so the remedy is a member alias of one declaring module.
ppResError (AmbiguousQualifiedOccurrence n imps decls _) =
  let alias = fst (splitDotted n)
  "ambiguous occurrence: `\{n}` is bound through the alias `\{alias}` (importing \{joinWith ", " (map (m => "`" ++ m ++ "`") (dedup imps))}) to \{intToString (listLen decls)} declarations, in \{ambigModPhrase (map (d => d.adModule) decls)}; an alias does not separate the declarations it carries, so \{declRemedy "import it under a member alias from the module that declares the one you mean" (++ " as <name>") decls}"
ppResError (AmbiguousPrivateOccurrence n subj mods _) =
  "ambiguous occurrence: `\{n}` is private to `\{subj}`, the subject of this test module, and is also exported by \{ambigModPhrase mods}; import it from only one of them, or under an alias with `import <mod>.{\{n} as <alias>}`"
-- An alias separates two modules' constructors as it separates their types: the
-- strip shortens `A.T` to `T` and stamps it with the declaration the scope binds
-- `A.T` to.  [n] is itself dotted when two imports share one alias.
ppResError (AmbiguousConstructor n mods _) =
  "ambiguous constructor: `\{n}` is brought into scope by \{ambigModPhrase mods}; qualify it with a module alias, `import <mod> as <alias>` then `<alias>.\{dottedBare n}`"
-- `import m as A` binds m's TYPES as `A.name`, same as it does values (#2412,
-- `docs/spec/SYNTAX.md` "Import aliasing"), so qualifying with a module alias
-- resolves the collision the same way it does for an ordinary value — offer it.
ppResError (AmbiguousType n mods _) =
  "ambiguous type: `\{n}` is brought into scope by \{ambigModPhrase mods}; qualify it with a module alias, `import <mod> as <alias>` then `<alias>.\{dottedBare n}`"
-- The type remedy above now reaches an interface too: since #1287 an alias
-- qualifies an interface in all four occurrence positions, and two same-named
-- interfaces reached that way stay distinct, because an interface occurrence is
-- resolved against its declaring module rather than a bare-keyed table. A MEMBER
-- alias is still impossible — only a value member may be renamed, so
-- `import m.{Foo as Bar}` is rejected — so the message offers the two fixes that
-- exist and not that one.
ppResError (UnboundAuthority n _) =
  "unknown authority `\{n}`: an authority name must be bound to its left in the same signature, such as `(\{n} : String) -> <FileRead \{n}>`; bind it there or write the label bare"
ppResError (UnboundSuperVariable iface v params _) =
  "`\{v}` in the `requires` clause of interface `\{iface}` is not one of its type parameters; a superinterface takes the parameters of the interface that requires it (here \{S.join ", " (map (p => "`\{p}`") params)})"
ppResError (UnboundHeadVariable keyword name params v _) =
  let remedy =
    optionOr
      "declare it on the head, `\{keyword} \{joinWith " " (name :: params ++ [v])} = ...`"
      (lowerTypeHelp v)
  "type variable `\{v}` is not a parameter of `\{name}`; \{remedy}"
ppResError (UnboundHeadRow keyword name params v _) =
  "effect row variable `\{v}` is not a parameter of `\{name}`, so the row it ends would be read as closed; declare it on the head, `\{keyword} \{joinWith " " (name :: params ++ ["(\{v} : Effect)"])} = ...`, or write the row without it"
ppResError (UnboundRequireVariable req iface v _) =
  "type variable `\{v}` of `requires \{req}` is not in the head of this `impl \{iface}`; a `requires` clause can only name the head's type variables"
ppResError (MisplacedAuthorityBinder n _) =
  "a named argument `(\{n} : ...)` can only be the argument of an arrow; move it to an arrow's argument position or drop the name"
ppResError (MisplacedContext InsideType ifaces _) =
  "the \{contextPhrase ifaces} is written inside a type, where it constrains nothing; a context goes at the start of a signature, before the whole type"
ppResError (MisplacedContext OnAlias ifaces _) =
  "the \{contextPhrase ifaces} is written in a type alias, which cannot carry one: a signature that names the alias would not have it; write the context on each signature that uses the alias"
ppResError (MisplacedContext OnField ifaces _) =
  "the \{contextPhrase ifaces} is written on a constructor's field, which cannot carry one; write it on the signatures of the functions that use the field"
ppResError (AmbiguousEffect n mods _) =
  "ambiguous effect label: `\{n}` is declared by \{ambigModPhrase mods}, and both are in scope; name the one you mean in one import\{optionOr "" (map (choices => ", \{choices},") (importChoices n mods))} and in no other"
ppResError (AmbiguousInterface n mods _) =
  "ambiguous interface: `\{n}` is brought into scope by \{ambigModPhrase mods}; qualify it with a module alias, `import <mod> as <alias>` then `<alias>.\{dottedBare n}`"
ppResError (InternalExternAccess n cls _) =
  "`\{n}` is an internal-only primitive and cannot be used outside the standard library; \{internalRemedy cls}"
ppResError (InternalExternWrapped n mid member _) =
  "`\{n}` is an internal-only primitive and cannot be used outside the standard library; the library's function for it is `\{member}` of `\{mid}`: add `import \{mid}.{\{member}}`"
-- The message puts the rule on the declaration: the two interfaces may have
-- disjoint receivers, so no use of the method need be ambiguous.  A prelude method
-- of the same name is not this error (docs/spec/SHADOW-SEMANTICS.md S1-PRELUDE).
ppResError (DuplicateInterfaceMethod m a b _) =
  "method `\{m}` is declared by two interfaces in this module, `\{a}` and `\{b}`; rename it in one of them"
ppResError (DuplicateMethodValue n i _) =
  "duplicate definition of `\{n}`: this module declares it as a method of interface `\{i}` and as a top-level binding; rename one of them"
ppResError (ImportOwnName n _ own) =
  "`\{n}` is imported here and also declared in this module\{ownDeclText own}; rename one of them"
ppResError (DuplicateReexport n a b _) =
  "`\{n}` is re-exported here from `\{b}` and also from `\{a}`, and they are two declarations; re-export one of them"
ppResError (ReassignImmutable n _) =
  "cannot reassign `\{n}`: bindings are immutable; shadow it with `let \{n} = ...`, or make it a `Ref` and write `\{n} := ...`"
ppResError (AssignUnbound n _) =
  "no `\{n}` is defined here to assign to; a definition inside a block starts with `let`, as in `let \{n} = ...`"
ppResError (ForeignCall _ _ message _) = message

-- The message of an error about a type that a library module exports abstractly.  Its
-- declaration is not the program's to change.
libraryError : ResError -> Option String
libraryError (AbstractCtorUnbound n m _) =
  Some
    "unknown constructor `\{n}`: `\{dottedBare n}` is exported abstractly by `\{m}`, so \{throughModule m}"
libraryError (AbstractCtorImport n t m _) =
  Some
    "`\{n}` is a constructor of `\{t}`, which module `\{m}` exports abstractly, so \{throughModule m}"
libraryError (AbstractFieldUse n t m _) =
  Some
    "`\{n}` is a field of `\{t}`, which module `\{m}` exports abstractly, so \{throughModule m}"
libraryError (NoExportedConstructors n m _ (Some (_, DeclAbstractData))) =
  Some
    "`\{n}` exports no constructors from module `\{m}`, which exports it abstractly; remove `(..)`"
-- lint-disable-next-line rule-walker-wildcard
libraryError _ = None

throughModule : String -> String
throughModule m =
  "a value of it is made and read by the functions of `\{m}` alone"

-- Where else the mistake that [e] reports shows: the lines of the same name, then the
-- other names, each with its first line.
export
otherPlaces : ResError -> String
otherPlaces (Repeated first others) = otherPlacesOf first others
-- lint-disable-next-line rule-walker-wildcard
otherPlaces _ = ""

otherPlacesOf : ResError -> List ResError -> String
otherPlacesOf first repeats =
  let own = resErrorName first
  let linesOf name =
    repeats
      |> filter (e => resErrorName e == name)
      |> filterMap (map locLine << resErrorLoc)
      |> unique
  let others = otherNames first repeats
  let shown n = match linesOf (Some n)
    l :: _ => "`\{n}` (line \{intToString l})"
    [] => "`\{n}`"
  let othersText = match others
    [] => ""
    _ => "; the same import binds \{someOf 4 shown others}"
  let again = match (linesOf own, map locLine (resErrorLoc first))
    ([line], Some at) if line == at => ", and again on this line"
    (lines, at) => againOnLines (filterList (l => Some l /= at) lines)
  "\{again}\{othersText}"

-- The lines a mistake shows on again, after the text that reports it.
export
againOnLines : List Int -> String
againOnLines [] = ""
againOnLines [l] = ", and again on line \{intToString l}"
againOnLines ls = ", and again on lines \{someOf 3 intToString ls}"

-- `a`, `a and b`, `a, b and c`, each item as [show] writes it; past [n] items, how many
-- more there are.
someOf : Int -> (a -> String) -> List a -> String
someOf n show items =
  let more = listLen items - n
  let shown =
    if more > 1 then
      map show (take n items) ++ ["\{intToString more} more"]
    else
      map show items
  match reverseL shown
    lastItem :: earlier@(_ :: _) =>
      "\{joinWith ", " (reverseL earlier)} and \{lastItem}"
    _ => joinWith ", " shown

-- Stable diagnostic code (DIAGNOSTIC-CODES-DESIGN §2) for a resolve error — one
-- `R-*` code per ResError constructor.  Authored here (a single chokepoint), so
-- the two ResError→Diag conversion sites need no per-call-site change.  Codes are
-- append-only; never renumber.
export
resErrorCode : ResError -> DiagCode
resErrorCode (UnboundVariable _ _ _) = RUnbound
resErrorCode (UnboundVariableExported _ _ _) = RUnbound
resErrorCode (UnboundVariableRenamed _ _ _ _) = RUnbound
resErrorCode (UnboundVariableIsModule _ _ _) = RUnbound
resErrorCode (Within _ e) = resErrorCode e
resErrorCode (TypeAsValue _ inPattern _) =
  if inPattern then RUnknownCtor else RUnbound
resErrorCode (UnboundVariableIsField _ _ _) = RUnbound
resErrorCode (UnboundVariableIsUnimportedModule _ _ _ _) = RUnbound
resErrorCode (UnboundQualifiedElsewhere _ _ _ _) = RUnbound
resErrorCode (UnboundQualifiedMember _ _ _ _ _) = RUnbound
resErrorCode (TypeAsQualifier _ _ inPattern _) =
  if inPattern then RUnknownCtor else RUnbound
resErrorCode (UnknownConstructor _ _ _ _) = RUnknownCtor
resErrorCode (UnknownType _ _ _) = RUnknownType
resErrorCode (UnknownTypeExported _ _ _) = RUnknownType
resErrorCode (UnboundQualifier _ _ e) = resErrorCode e
resErrorCode (Repeated e _) = resErrorCode e
resErrorCode (InterfaceAsType _ _ _) = RUnknownType
resErrorCode (UnknownEffect _ _) = RUnknownEffect
resErrorCode (UnknownField _ _ _) = RUnknownField
resErrorCode (FieldNotInRecord _ _ _ _) = RFieldNotInRecord
resErrorCode (UpdateOfPositionalCtor _ _) = RFieldNotInRecord
resErrorCode (PatternOfPositionalCtor _ _ _) = RUnknownField
resErrorCode (DuplicateDefinition _ _ _) = RDuplicateDef
resErrorCode (UnknownInterface _ _) = RUnknownInterface
resErrorCode (TypeAsInterface _ _) = RUnknownInterface
resErrorCode (MethodNotInInterface _ _ _) = RMethodNotInInterface
resErrorCode (ExternWithBody _ _) = RExternWithBody
resErrorCode (PrivateNameAccess _ _ _ _) = RPrivateName
resErrorCode (PrivateNameElsewhere _ _ _ _) = RPrivateName
resErrorCode (UnexportedName _ _ _) = RPrivateName
resErrorCode (PreludeNameImport _ _ _) = RPrivateName
resErrorCode (PreludeNameMeant _ _ _ _) = RPrivateName
resErrorCode (NoExportedConstructors _ _ _ _) = RNoExportedCtors
resErrorCode (NewtypeCtorNotExported _ _ _) = RNewtypeCtorPrivate
resErrorCode (PrivilegedReexport _ _ _) = RPrivilegedReexport
resErrorCode (SettledConstructors _ _ _ _) = RNoExportedCtors
resErrorCode (BareCtorImport _ _ _ _) = RBareCtorImport
resErrorCode (AbstractCtorImport _ _ _ _) = RAbstractCtorImport
resErrorCode (AbstractFieldUse _ _ _ _) = RUnknownField
resErrorCode (TypeOnlyCtor _ _ _ _) = RUnknownCtor
resErrorCode (NewtypeCtorUnbound _ _) = RUnknownCtor
resErrorCode (AbstractCtorUnbound _ _ _) = RUnknownCtor
resErrorCode (CtorTypeNotImported _ _ _) = RUnknownCtor
resErrorCode (EffectLabelNoMembers _ _ _) = REffectLabelNoMembers
resErrorCode (UnknownModule _ _) = RUnknownModule
resErrorCode (NonRecursiveValueLet _ _) = RNonrecValueLet
resErrorCode (DuplicateBinding _ _) = RDuplicateBinding
resErrorCode (DuplicateValueBinding _ _) = RDupBinding
resErrorCode (ClauseArityMismatch _ _ _ _) = RClauseArity
resErrorCode (DuplicateSignature _ _ _) = RDuplicateSignature
resErrorCode (OrphanSignature _ _ _) = ROrphanSignature
resErrorCode (DefaultWithoutSignature _ _ _) = RDefaultWithoutSignature
resErrorCode (DuplicateBinder _ _ _) = RDupBinder
resErrorCode (AsPatternMisplaced _) = RAsPatternMisplaced
resErrorCode (OrPatternMisplaced _) = ROrPatternMisplaced
resErrorCode (OrPatternBinders _ _ _ _) = ROrPatternBinders
resErrorCode (AmbiguousOccurrence _ _ _ _) = RAmbiguousOccurrence
resErrorCode (AmbiguousPrivateOccurrence _ _ _ _) = RAmbiguousOccurrence
resErrorCode (AmbiguousQualifiedOccurrence _ _ _ _) = RAmbiguousOccurrence
resErrorCode (AmbiguousConstructor _ _ _) = RAmbiguousCtor
resErrorCode (AmbiguousType _ _ _) = RAmbiguousType
resErrorCode (AmbiguousInterface _ _ _) = RAmbiguousInterface
resErrorCode (AmbiguousEffect _ _ _) = RAmbiguousEffect
resErrorCode (UnboundAuthority _ _) = RUnboundAuthority
resErrorCode (UnboundSuperVariable _ _ _ _) = RUnboundTypeVar
resErrorCode (UnboundHeadVariable _ _ _ _ _) = RUnboundTypeVar
resErrorCode (UnboundHeadRow _ _ _ _ _) = RUnboundTypeVar
resErrorCode (UnboundRequireVariable _ _ _ _) = RUnboundTypeVar
resErrorCode (MisplacedAuthorityBinder _ _) = RMisplacedAuthorityBinder
resErrorCode (MisplacedContext _ _ _) = RMisplacedContext
resErrorCode (InternalExternAccess _ _ _) = RInternalExtern
resErrorCode (InternalExternWrapped _ _ _ _) = RInternalExtern
resErrorCode (ReassignImmutable _ _) = RImmutableAssign
resErrorCode (AssignUnbound _ _) = RUnbound
resErrorCode (ForeignCall _ isUnbound _ _) =
  if isUnbound then RUnbound else TNotAFunction
resErrorCode (DuplicateInterfaceMethod _ _ _ _) = RDuplicateIfaceMethod
resErrorCode (DuplicateMethodValue _ _ _) = RDuplicateMethodValue
resErrorCode (ImportOwnName _ _ _) = RImportOwnName
resErrorCode (DuplicateReexport _ _ _ _) = RDuplicateReexport

-- Two modules → "both `a` and `b`";
-- otherwise a comma-separated list of backtick-quoted module names.
ambigModPhrase : List String -> String
ambigModPhrase (a :: b :: []) = "both `\{a}` and `\{b}`"
ambigModPhrase mods = joinWith ", " (map (m => "`" ++ m ++ "`") mods)

-- The remedy of an ambiguous occurrence: [lead], then an import of each
-- declaration whose module names it alone, its member spelled by [member] from
-- the declared name; then each declaring module that names its own only beside
-- another declaration, which no import of it can separate.
declRemedy : String -> (String -> String) -> List AmbigDecl -> String
declRemedy lead member decls =
  let imports =
    map
      (d => "`import \{d.adModule}.{\{member d.adName}}`")
      (filterList (d => d.adAlone) decls)
  let shared =
    map
      (d =>
        "`\{d.adModule}` declares a `\{d.adName}` and also re-exports another, which no import of `\{d.adModule}` separates")
      (filterList (d => not d.adAlone) decls)
  let named = match imports
    [] => "no import names one of them alone"
    _ => "\{lead}: \{joinWith " or " imports}"
  joinWith "; " (named :: shared)

-- A member import of declared name [d] under the local spelling [n].
localMember : String -> String -> String
localMember n d = if d == n then d else "\{d} as \{n}"

ownDeclText : Option OwnDecl -> String
ownDeclText None = ""
ownDeclText (Some (OwnValue l)) = " at line " ++ intToString l
ownDeclText (Some (OwnType l)) = " at line " ++ intToString l
ownDeclText (Some (OwnCtorOf t l)) =
  let decl = backticked ("data " ++ t)
  ", by \{decl} at line \{intToString l}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "foreign_names") ((mem "foreignCtorAliases" false) (mem "foreignValueAliases" false) (mem "haskellCtorAliases" false) (mem "haskellTypeAliases" false) (mem "haskellValueAliases" false) (mem "lowerTypeHelp" false) (mem "suggestionNote" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "locLine" false) (mem "Loc" true) (mem "Ns" true))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "spellingNs" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "TypeDeclKind" true))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtInEffects" false) (mem "builtinTypeNames" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "AmbigDecl" true) (mem "ErrorContext" true) (mem "ModuleMember" true) (mem "ResError" true) (mem "OwnDecl" true) (mem "resErrorDidYouMean" false) (mem "resErrorName" false) (mem "mistakeOf" false) (mem "resErrorLoc" false) (mem "ContextPlace" true) (mem "locKey" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true))))
(DTypeSig true "resErrorHelp" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "resErrorHelp" ((PVar "e")) (EMatch (EApp (EVar "resErrorDidYouMean") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "bad") (PVar "sug"))) () (EBlock (DoLet false false (PVar "advice") (EApp (EApp (EApp (EVar "resSuggestionAdvice") (EApp (EVar "mistakeOf") (EVar "e"))) (EVar "bad")) (EVar "sug"))) (DoLet false false (PVar "separator") (EIf (EBinOp "==" (EVar "advice") (ELit (LString ""))) (ELit (LString " ")) (ELit (LString "; ")))) (DoLet false false (PVar "note") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "separator") (EVar "$sec$s")))) (EApp (EApp (EVar "suggestionNote") (EApp (EVar "dottedBare") (EVar "bad"))) (EApp (EVar "dottedBare") (EVar "sug")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "`?"))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "resImportHelp") (EVar "e")))))
(DTypeSig false "resImportHelp" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "resImportHelp" ((PCon "UnboundVariableExported" (PVar "n") (PVar "ms") PWild)) (EApp (EApp (EVar "importHelp") (EListLit (EVar "n"))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "UnknownTypeExported" (PVar "n") (PVar "ms") PWild)) (EApp (EApp (EVar "importHelp") (EListLit (EVar "n"))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "Repeated" (PAs "first" (PCon "UnboundVariableExported" (PVar "n") (PVar "ms") PWild)) (PVar "others"))) (EApp (EApp (EVar "importHelp") (EBinOp "::" (EVar "n") (EApp (EApp (EVar "otherNames") (EVar "first")) (EVar "others")))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "Repeated" (PAs "first" (PCon "UnknownTypeExported" (PVar "n") (PVar "ms") PWild)) (PVar "others"))) (EApp (EApp (EVar "importHelp") (EBinOp "::" (EVar "n") (EApp (EApp (EVar "otherNames") (EVar "first")) (EVar "others")))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resImportHelp") (EVar "e")))
(DFunDef false "resImportHelp" ((PCon "Within" (PCon "CalledElsewhere" (PVar "call")) PWild)) (EApp (EVar "Some") (EVar "call")))
(DFunDef false "resImportHelp" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resImportHelp") (EVar "e")))
(DFunDef false "resImportHelp" ((PCon "UnboundQualifier" (PVar "q") (PVar "ms") PWild)) (EMatch (EApp (EApp (EVar "filter") (EVar "isImportSpelling")) (EVar "ms")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EBlock (DoLet false false (PVar "choices") (EApp (EVar "orChoices") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EVar "backticked") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (EVar "importable")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ", which binds the qualifier `"))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "`")))))))))
(DFunDef false "resImportHelp" ((PCon "UnboundVariableIsField" (PVar "n") (PVar "owner") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a field of `"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`, and a field is read from its record, as in `x."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))))
(DFunDef false "resImportHelp" ((PCon "UnknownField" PWild (PVar "help") PWild)) (EVar "help"))
(DFunDef false "resImportHelp" ((PCon "FieldNotInRecord" PWild PWild (PVar "help") PWild)) (EVar "help"))
(DFunDef false "resImportHelp" ((PCon "UnknownType" (PLit (LString "IO")) PWild (PCon "None"))) (EApp (EVar "Some") (ELit (LString "`IO` is an effect, written in angle brackets before the result type, as in `String -> <IO> Unit`"))))
(DFunDef false "resImportHelp" ((PCon "UnknownEffect" (PVar "n") PWild)) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "builtinTypeNames")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, and a type's arguments follow its name with a space, as in `List "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString "Mut"))) (EBinOp "/=" (EVar "n") (ELit (LString "Panic")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in labels are ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "builtInEffects")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "resImportHelp" ((PCon "InterfaceAsType" (PVar "n") (PVar "iface") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` is an interface, not a type"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "haskellNote") (EVar "n")) (EVar "iface")))) (ELit (LString ": write a type variable and constrain it, as in `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " a => …`")))))
(DFunDef false "resImportHelp" ((PCon "CtorTypeNotImported" PWild (PVar "homes") PWild)) (EMatch (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "isImportSpelling") (EVar "fst"))) (EVar "homes")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EVar "map") (EVar "ctorImport")) (EVar "importable"))))) (ELit (LString "")))))))
(DFunDef false "resImportHelp" ((PCon "PrivateNameElsewhere" (PVar "n") PWild (PVar "ms") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is exported by ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EVar "map") (EVar "backticked")) (EApp (EApp (EVar "filter") (EVar "isImportSpelling")) (EVar "ms")))))) (ELit (LString ": write "))) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ""))))) (EApp (EApp (EVar "importChoices") (EVar "n")) (EVar "ms"))))
(DFunDef false "resImportHelp" (PWild) (EVar "None"))
(DTypeSig false "importHelp" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "importHelp" ((PVar "names") (PVar "ms")) (EApp (EApp (EVar "map") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "preludeNameNote")) (EVar "names"))))) (ELit (LString ""))))) (EApp (EApp (EVar "importChoices") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names"))) (EVar "ms"))))
(DTypeSig false "otherNames" (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "otherNames" ((PVar "first") (PVar "others")) (EApp (EVar "dedup") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "Some") (EVar "n")) (EApp (EVar "resErrorName") (EVar "first"))))) (EApp (EApp (EVar "filterMap") (EVar "resErrorName")) (EVar "others")))))
(DTypeSig true "repeatsOf" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyTuple (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "repeatsOf" ((PAs "e" (PCon "Repeated" (PVar "first") (PVar "others")))) (EBlock (DoLet false false (PVar "shared") (EMatch (EVar "first") (arm (POr (PCon "UnboundVariableExported" PWild PWild PWild) (PCon "UnknownTypeExported" PWild PWild PWild)) () (EApp (EVar "resErrorHelp") (EVar "e"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "orElse") (EVar "shared")) (EApp (EVar "resErrorHelp") (EVar "o")))))) (EVar "others")))))
(DFunDef false "repeatsOf" (PWild) (EListLit))
(DTypeSig true "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EMatch (EApp (EVar "resErrorHelp") (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "e")))) (ELit (LString "\n  help: "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "ppResError") (EVar "e")))))
(DTypeSig false "resSuggestionAdvice" (TyFun (TyCon "ResError") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "resSuggestionAdvice" ((PCon "UnboundVariableRenamed" PWild PWild (PVar "ms") PWild) PWild (PVar "sug")) (EBlock (DoLet false false (PVar "choices") (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "spellingNs") (EVar "sug")) (EVar "NsCtor")) (EApp (EApp (EVar "S.contains") (ELit (LString "."))) (EVar "sug"))) (EApp (EVar "moduleImportChoices") (EVar "ms")) (EApp (EApp (EVar "importChoices") (EVar "sug")) (EVar "ms")))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString " add ")) (EVar "$sec$s")))) (EVar "choices"))))))
(DFunDef false "resSuggestionAdvice" ((PCon "UnboundVariable" PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "UnknownConstructor" PWild PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "UnknownType" PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "PrivateNameAccess" PWild PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "UnknownInterface" PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" (PWild PWild PWild) (ELit (LString "")))
(DTypeSig false "typeAsQualifierText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "typeAsQualifierText" ((PVar "written") (PVar "q") (PVar "member") (PVar "inPattern")) (EBlock (DoLet false false (PVar "what") (EIf (EVar "inPattern") (ELit (LString "unknown constructor")) (ELit (LString "unbound variable")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "` is a type, not a module; write `"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` alone"))))))
(DTypeSig false "contextPhrase" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "contextPhrase" ((PVar "ifaces")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "`"))))) (EVar "ifaces"))))) (ELit (LString " context"))))
(DTypeSig false "ctorImport" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "ctorImport" ((PTuple (PVar "m") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "(..)}`"))))
(DTypeSig false "renderBinderSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderBinderSet" ((PList)) (ELit (LString "no names")))
(DFunDef false "renderBinderSet" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "`"))))) (EVar "xs"))))
(DTypeSig true "dottedBare" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dottedBare" ((PVar "n")) (EApp (EVar "snd") (EApp (EVar "splitDotted") (EVar "n"))))
(DTypeSig false "splitDotted" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitDotted" ((PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "a") (PVar "bare")) () (ETuple (EVar "a") (EVar "bare"))) (arm PWild () (ETuple (ELit (LString "")) (EVar "n")))))
(DTypeSig false "preludeNameNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeNameNote" ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases"))) (arm (PCon "Some" (PVar "sug")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; or write `")) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "`, the prelude's name for what other languages call `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "isHaskellAliasPair" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isHaskellAliasPair" ((PVar "bad") (PVar "sug")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "haskellTypeAliases"))) (EVar "sug")) (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "haskellValueAliases"))) (EVar "sug"))) (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "haskellCtorAliases"))) (EVar "sug"))))
(DTypeSig false "optStrEq" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "optStrEq" ((PCon "Some" (PVar "x")) (PVar "sug")) (EBinOp "==" (EVar "x") (EVar "sug")))
(DFunDef false "optStrEq" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "haskellNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellNote" ((PVar "bad") (PVar "sug")) (EIf (EApp (EApp (EVar "isHaskellAliasPair") (EVar "bad")) (EVar "sug")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (Haskell's `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is `"))) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "` in Medaka)"))) (EIf (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "foreignCtorAliases"))) (EVar "sug")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (Rust's `Ordering::")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is the `Ordering` constructor `"))) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "` in Medaka)"))) (ELit (LString "")))))
(DTypeSig false "placeholderNote" (TyCon "String"))
(DFunDef false "placeholderNote" () (ELit (LString "`_` stands only for the missing right operand of an operator section, as in `(2 * _)`; for a missing left operand put the operator first, as in `(* 2)`, and anywhere else write a lambda, `x => ...`")))
(DTypeSig true "foreignKeywordNotes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignKeywordNotes" () (EListLit (ETuple (ELit (LString "while")) (ELit (LString "Medaka has no `while`; write a recursive function"))) (ETuple (ELit (LString "return")) (ELit (LString "a body's value is its last expression, so drop `return`; inside a `do` block write `pure`"))) (ETuple (ELit (LString "null")) (EVar "noNullNote")) (ETuple (ELit (LString "nil")) (EVar "noNullNote")) (ETuple (ELit (LString "undefined")) (ELit (LString "there is no undefined value; stop the program with `panic \"...\"`, or return an `Option`"))) (ETuple (ELit (LString "try")) (EVar "noExceptionsNote")) (ETuple (ELit (LString "catch")) (EVar "noExceptionsNote")) (ETuple (ELit (LString "raise")) (EVar "raiseNote")) (ETuple (ELit (LString "throw")) (EVar "raiseNote")) (ETuple (ELit (LString "is")) (ELit (LString "compare with `==`, or take an `Option` apart with `match`"))) (ETuple (ELit (LString "console")) (ELit (LString "print a line with `println`"))) (ETuple (ELit (LString "printf")) (EVar "interpolationNote")) (ETuple (ELit (LString "sprintf")) (EVar "interpolationNote")) (ETuple (ELit (LString "format")) (EVar "interpolationNote")) (ETuple (ELit (LString "switch")) (ELit (LString "Medaka has no `switch`; write `match e` with indented `pattern => body` arms"))) (ETuple (ELit (LString "new")) (ELit (LString "Medaka has no `new`; a value is built by its constructor, as in `Point 1 2`"))) (ETuple (ELit (LString "self")) (ELit (LString "a method's value is a parameter of its own, as in `area s = ...`"))) (ETuple (ELit (LString "this")) (ELit (LString "a method's value is a parameter of its own, as in `area s = ...`"))) (ETuple (ELit (LString "await")) (ELit (LString "a call does its I/O where it stands and returns its result, so drop `await`; `import async.{await}` is for a started `Task`"))) (ETuple (ELit (LString "assert")) (ELit (LString "stop the program on a failed check with `if not cond then panic \"...\"`, or write a `test`")))))
(DTypeSig false "noNullNote" (TyCon "String"))
(DFunDef false "noNullNote" () (ELit (LString "Medaka has no null; a value that may be missing is an `Option`, `None` or `Some x`, and a container is tested with `isEmpty`")))
(DTypeSig false "noExceptionsNote" (TyCon "String"))
(DFunDef false "noExceptionsNote" () (ELit (LString "Medaka has no exceptions; a function that can fail returns a `Result`, and its caller matches on `Ok` and `Err`")))
(DTypeSig false "raiseNote" (TyCon "String"))
(DFunDef false "raiseNote" () (ELit (LString "Medaka has no exceptions; return `Err e` for a failure the caller handles, or stop the program with `panic \"...\"`")))
(DTypeSig false "interpolationNote" (TyCon "String"))
(DFunDef false "interpolationNote" () (ELit (LString "a value goes into a string by interpolation, as in `\"total: \\{n}\"`")))
(DTypeSig true "dedupResErrors" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "dedupResErrors" ((PVar "es")) (EApp (EApp (EVar "dedupBy") (EVar "resErrorDedupKey")) (EVar "es")))
(DTypeSig false "resErrorDedupKey" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorDedupKey" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resErrorCode") (EVar "e")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "e")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "locKey") (EApp (EVar "resErrorLoc") (EVar "e"))))) (ELit (LString ""))))
(DTypeSig false "backticked" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "backticked" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "s")) (ELit (LString "`"))))
(DTypeSig false "moduleImportChoices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleImportChoices" ((PVar "ms")) (EMatch (EApp (EApp (EVar "filter") (EVar "isImportSpelling")) (EVar "ms")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EApp (EVar "Some") (EApp (EVar "orChoices") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))) (EVar "importable")))))))
(DTypeSig false "importChoices" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "importChoices" ((PVar "n") (PVar "ms")) (EMatch (EApp (EApp (EVar "filter") (EVar "isImportSpelling")) (EVar "ms")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EApp (EVar "Some") (EApp (EVar "orChoices") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "}`"))))) (EVar "importable")))))))
(DTypeSig false "isImportSpelling" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSpelling" ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "/"))) (EVar "m"))))
(DTypeSig true "spellImports" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnboundVariableExported" (PVar "n") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EApp (EApp (EVar "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "Within" (PVar "c") (PVar "e"))) (EApp (EApp (EVar "Within") (EVar "c")) (EApp (EApp (EVar "spellImports") (EVar "spellingOf")) (EVar "e"))))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnboundVariableRenamed" (PVar "n") (PVar "sug") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "UnboundVariableRenamed") (EVar "n")) (EVar "sug")) (EApp (EApp (EVar "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnknownTypeExported" (PVar "n") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EApp (EApp (EVar "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnboundQualifier" (PVar "q") (PVar "ms") (PVar "e"))) (EApp (EApp (EApp (EVar "UnboundQualifier") (EVar "q")) (EApp (EApp (EVar "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "e")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "Repeated" (PVar "e") (PVar "places"))) (EApp (EApp (EVar "Repeated") (EApp (EApp (EVar "spellImports") (EVar "spellingOf")) (EVar "e"))) (EVar "places")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "PrivateNameElsewhere" (PVar "n") (PVar "m") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "PrivateNameElsewhere") (EVar "n")) (EVar "m")) (EApp (EApp (EVar "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "CtorTypeNotImported" (PVar "n") (PVar "homes") (PVar "l"))) (EApp (EApp (EApp (EVar "CtorTypeNotImported") (EVar "n")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "t"))) (ETuple (EApp (EVar "spellingOf") (EVar "m")) (EVar "t")))) (EVar "homes"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "TypeOnlyCtor" (PVar "n") (PVar "t") (PVar "m") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "TypeOnlyCtor") (EVar "n")) (EVar "t")) (EApp (EVar "spellingOf") (EVar "m"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "BareCtorImport" (PVar "n") (PVar "t") (PVar "homes") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "BareCtorImport") (EVar "n")) (EVar "t")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "d"))) (ETuple (EVar "m") (EApp (EVar "spellingOf") (EVar "d"))))) (EVar "homes"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "NoExportedConstructors" (PVar "n") (PVar "m") (PVar "l") (PCon "Some" (PTuple (PVar "d") (PCon "DeclData"))))) (EApp (EApp (EApp (EApp (EVar "NoExportedConstructors") (EVar "n")) (EVar "m")) (EVar "l")) (EApp (EVar "Some") (ETuple (EApp (EVar "spellingOf") (EVar "d")) (EVar "DeclData")))))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "SettledConstructors" (PVar "n") (PVar "m") (PVar "d") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "SettledConstructors") (EVar "n")) (EVar "m")) (EApp (EVar "spellingOf") (EVar "d"))) (EVar "l")))
(DFunDef false "spellImports" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "orChoices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "orChoices" ((PVar "choices")) (EMatch (EApp (EVar "reverseL") (EVar "choices")) (arm (PList) () (ELit (LString ""))) (arm (PList (PVar "only")) () (EVar "only")) (arm (PCons (PVar "lastChoice") (PVar "earlier")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "reverseL") (EVar "earlier"))))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EVar "lastChoice"))) (ELit (LString ""))))))
(DTypeSig false "internalRemedy" (TyFun (TyCon "TrustClass") (TyCon "String")))
(DFunDef false "internalRemedy" ((PCon "TrustOwnProject")) (ELit (LString "add `allow-internal = true` to the project's `medaka.toml`")))
(DFunDef false "internalRemedy" ((PCon "TrustDependency")) (ELit (LString "a dependency's module is never allowed an internal primitive, whatever its own `medaka.toml` says")))
(DFunDef false "internalRemedy" ((PCon "TrustNoProject")) (ELit (LString "add a `medaka.toml` with `allow-internal = true` next to the file")))
(DFunDef false "internalRemedy" ((PCon "TrustWorkingDirectory")) (ELit (LString "add a `medaka.toml` with `allow-internal = true` to the working directory")))
(DFunDef false "internalRemedy" ((PCon "TrustNoFile")) (ELit (LString "a program text with no file is never allowed an internal primitive")))
(DFunDef false "internalRemedy" ((PCon "TrustHeld")) (ELit (LString "a program held to a policy or read for its manifest is never allowed one by its own `medaka.toml`")))
(DTypeSig false "newtypeCtorRemedy" (TyCon "String"))
(DFunDef false "newtypeCtorRemedy" () (ELit (LString "a `newtype` constructor is always module-private; expose it with an accessor function")))
(DTypeSig false "withheldCtorRemedy" (TyFun (TyCon "TypeDeclKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclNewtype") PWild PWild) (EVar "newtypeCtorRemedy"))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclAbstractData") (PVar "t") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` is exported abstractly by `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`; declare it a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`"))))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclAlias") (PVar "t") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` is a `type` alias declared in `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "` and has no constructors"))))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclData") (PVar "t") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `import ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "(..)}`"))))
(DTypeSig true "ppResError" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "ppResError" ((PCon "UnboundVariable" (PLit (LString "_")) PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `_`: ")) (EApp (EVar "$core.display") (EVar "placeholderNote"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "UnboundVariable" (PVar "n") PWild (PVar "s"))) (EMatch (EVar "s") (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "foreignKeywordNotes")) (arm (PCon "Some" (PVar "note")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))))))
(DFunDef false "ppResError" ((PCon "Within" (PCon "InLibrary") (PVar "e"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "ppResError") (EVar "e")))) (EApp (EVar "libraryError") (EVar "e"))))
(DFunDef false "ppResError" ((PCon "Within" (PCon "ColonPath") (PCon "TypeAsQualifier" (PVar "q") (PVar "member") (PVar "inPattern") PWild))) (EApp (EApp (EApp (EApp (EVar "typeAsQualifierText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))) (EVar "q")) (EVar "member")) (EVar "inPattern")))
(DFunDef false "ppResError" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "ppResError") (EVar "e")))
(DFunDef false "ppResError" ((PCon "TypeAsValue" (PVar "n") (PVar "inPattern") PWild)) (EBlock (DoLet false false (PVar "what") (EIf (EVar "inPattern") (ELit (LString "unknown constructor")) (ELit (LString "unbound variable")))) (DoLet false false (PVar "spelling") (EIf (EBinOp "==" (EVar "n") (ELit (LString "Unit"))) (ELit (LString "; its value is written `()`")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, not a value"))) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundVariableExported" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableRenamed" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsModule" (PVar "n") (PVar "member") PWild)) (EBlock (DoLet false false (PVar "advice") (EMatch (EVar "member") (arm (POr (PCon "QualifiedMember" (PVar "name")) (PCon "ScopedMember" (PVar "name"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))) (arm (PCon "NoMember") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a name of it is written `")) (EApp (EVar "$core.display") (EApp (EVar "moduleQualifier") (EVar "n")))) (ELit (LString ".name`, or bound by `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".{name}`")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an imported module, not a value; "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsField" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") PWild (PCon "ScopedMember" (PVar "name")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a module, not a value, and does not define `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; write `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` alone"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") PWild (PCon "QualifiedMember" (PVar "name")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a module this file does not import; write `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, or `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "name")))) (ELit (LString "}` to bind the name alone"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") (PVar "ms") (PCon "NoMember") PWild)) (EBlock (DoLet false false (PVar "valueNote") (EMatch (EVar "ms") (arm (PList) () (ELit (LString ""))) (arm PWild () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; for a value named `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, add "))) (EVar "$sec$s")))) (EApp (EApp (EVar "importChoices") (EVar "n")) (EVar "ms"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a module this file does not import; write `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleQualifier") (EVar "n")))) (ELit (LString ".name`, or `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".{name}` to bind a name of it"))) (EApp (EVar "$core.display") (EVar "valueNote"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundQualifiedElsewhere" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: the module that `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` names does not define `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; write `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "` unqualified"))))
(DFunDef false "ppResError" ((PCon "UnboundQualifiedMember" (PVar "n") (PVar "m") (PVar "b") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") (PVar "inPattern") PWild)) (EApp (EApp (EApp (EApp (EVar "typeAsQualifierText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))) (EVar "q")) (EVar "member")) (EVar "inPattern")))
(DFunDef false "ppResError" ((PCon "UnknownConstructor" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnknownTypeExported" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown type `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "ppResError") (EVar "e")))
(DFunDef false "ppResError" ((PAs "e" (PCon "Repeated" (PVar "first") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "first")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherPlaces") (EVar "e")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown type `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "InterfaceAsType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown type `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnknownEffect" (PVar "n") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "Mut"))) (EBinOp "==" (EVar "n") (ELit (LString "Panic")))) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown effect `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: the `Mut` and `Panic` purity labels were removed; delete the annotation"))) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown effect `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))))
(DFunDef false "ppResError" ((PCon "UnknownField" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown field `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "FieldNotInRecord" (PVar "f") (PVar "r") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UpdateOfPositionalCtor" (PVar "c") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` has no named fields, so `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " { … | … }` has nothing to update; to apply `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` to an updated record, put the update in parentheses: `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " ({ … | … })`"))))
(DFunDef false "ppResError" ((PCon "PatternOfPositionalCtor" (PVar "c") (PVar "fields") PWild)) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "fields")) (ELit (LInt 1))) (ELit (LString "field")) (ELit (LString "fields")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "fields")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown ")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` has no named fields; for a record inside `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "`, write that record's own pattern in parentheses, as in `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " (Point { x, y })`"))))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "built-in type")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a built-in type; rename the declaration"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "built-in constructor")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a built-in constructor; rename the constructor"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "prelude constructor")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a prelude constructor, and a program's constructor cannot reuse its name; rename the constructor"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "prelude interface")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a prelude interface, and a program's interface cannot share its name; rename the interface"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; rename this "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "UnknownInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown interface `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "TypeAsInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, not an interface: in a type, `=>` follows a constraint. To annotate a lambda's parameter, put the parameter in parentheses: `(x : T) => body`"))))
(DFunDef false "ppResError" ((PCon "MethodNotInInterface" (PVar "m") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "` has no method `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "ExternWithBody" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "extern `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` must not have a body"))))
(DFunDef false "ppResError" ((PCon "PrivateNameAccess" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "PrivateNameElsewhere" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnexportedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is declared there without `export`; add `export` to its declaration to import it"))))
(DFunDef false "ppResError" ((PCon "PreludeNameMeant" (PVar "n") (PVar "sug") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: it is `"))) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "` in Medaka, which is in the prelude and needs no import"))))
(DFunDef false "ppResError" ((PCon "PreludeNameImport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is in the prelude, so every module has it without an import; delete it from this import"))))
(DFunDef false "ppResError" ((PCon "NoExportedConstructors" (PVar "n") (PVar "m") PWild (PVar "via"))) (EMatch (EVar "via") (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclData"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which re-exports it without `(..)`; remove `(..)` or write `export import "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "(..)}` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`")))) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclAbstractData"))) ((GBool (EBinOp "==" (EVar "d") (EVar "m")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which exports it abstractly; remove `(..)` or declare `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`")))) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclAlias"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclAlias")) (EVar "n")) (EVar "d")))) (ELit (LString "; remove `(..)`")))) (arm (PCon "Some" (PTuple (PVar "d") (PVar "kind"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "kind")) (EVar "n")) (EVar "d")))) (ELit (LString ", or remove `(..)`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`; remove `(..)`"))))))
(DFunDef false "ppResError" ((PCon "NewtypeCtorNotExported" (PVar "n") (PVar "_m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors: "))) (EApp (EVar "$core.display") (EVar "newtypeCtorRemedy"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "SettledConstructors" (PVar "n") (PVar "m") (PVar "d") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, whose own constructors hide them; remove `(..)`, or "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclData")) (EVar "n")) (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "BareCtorImport" (PVar "n") (PVar "t") (PCon "Some" (PTuple (PVar "m") (PVar "d"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of the type `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`, which `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` does not export; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclData")) (EVar "t")) (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "BareCtorImport" (PVar "n") (PVar "t") (PCon "None") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`; import it as `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "(..)`"))))
(DFunDef false "ppResError" ((PCon "TypeOnlyCtor" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: importing the type `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` without `(..)` binds none of its constructors; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclData")) (EVar "t")) (EVar "m")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "NewtypeCtorUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "newtypeCtorRemedy"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "AbstractCtorUnbound" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclAbstractData")) (EApp (EVar "dottedBare") (EVar "n"))) (EVar "m")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "CtorTypeNotImported" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AbstractFieldUse" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a field of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly; declare `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AbstractCtorImport" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly; declare `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "PrivilegedReexport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` does not export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, and its test sibling may import it but not re-export it; drop `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` from this `export import` or import it without `export`"))))
(DFunDef false "ppResError" ((PCon "EffectLabelNoMembers" (PVar "n") (PVar "_m") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an effect label, not a type, and has no constructors; remove `(..)`"))))
(DFunDef false "ppResError" ((PCon "UnknownModule" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AsPatternMisplaced" PWild)) (ELit (LString "an `@` as-pattern is only allowed in a binding position: a lambda parameter, a do-block bind or a match pattern")))
(DFunDef false "ppResError" ((PCon "OrPatternMisplaced" PWild)) (ELit (LString "an or-pattern `(a | b)` is only allowed in a binding position: a lambda or function-clause parameter, a `let` left-hand side, a do-block bind or a match pattern")))
(DFunDef false "ppResError" ((PCon "OrPatternBinders" (PVar "xs") (PVar "ys") (PVar "steer") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the alternatives of an or-pattern must bind the same names, but one binds ")) (EApp (EVar "$core.display") (EApp (EVar "renderBinderSet") (EVar "xs")))) (ELit (LString " and another binds "))) (EApp (EVar "$core.display") (EApp (EVar "renderBinderSet") (EVar "ys")))) (ELit (LString ""))) (EIf (EVar "steer") (ELit (LString "; a match-arm guard uses `if`, not `|`")) (ELit (LString "")))))
(DFunDef false "ppResError" ((PCon "NonRecursiveValueLet" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not in scope in its own binding; a line indented deeper than the `let` continues it, and a recursive function is `let rec "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...` with a lambda on the right"))))
(DFunDef false "ppResError" ((PCon "DuplicateBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "clauses of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` must be contiguous; group its clauses and signature together"))))
(DFunDef false "ppResError" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; rename or remove this one"))))
(DFunDef false "ppResError" ((PCon "ClauseArityMismatch" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the clauses of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` must take the same number of parameters, but the first takes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "a")))) (ELit (LString " and this one takes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "b")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "DuplicateSignature" (PVar "n") PWild (PCon "Some" (PCon "Loc" PWild (PVar "l") PWild PWild PWild)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, first defined at line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString "; rename or remove this one"))))
(DFunDef false "ppResError" ((PCon "DuplicateSignature" (PVar "n") PWild (PCon "None"))) (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, first defined earlier in this file; rename or remove this one"))))
(DFunDef false "ppResError" ((PCon "OrphanSignature" (PVar "n") PWild (PCon "Some" PWild))) (EBinOp "++" (EBinOp "++" (ELit (LString "type signature for `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no binding in this module"))))
(DFunDef false "ppResError" ((PCon "OrphanSignature" (PVar "n") PWild (PCon "None"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type signature for `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no binding in this module; define `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` or remove the signature"))))
(DFunDef false "ppResError" ((PCon "DefaultWithoutSignature" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "` gives `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` a default body but no signature; an interface declares the type of each member: add `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : <type>` above the default"))))
(DFunDef false "ppResError" ((PCon "DuplicateBinder" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound more than once in this "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "; rename one occurrence"))))
(DFunDef false "ppResError" ((PCon "AmbiguousOccurrence" (PVar "n") (PVar "mods") (PVar "decls") PWild)) (EMatch (EApp (EVar "dedup") (EVar "mods")) (arm (PList (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "mods"))))) (ELit (LString " declarations imported from `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which exports both; an alias of that import binds both, so "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "declRemedy") (ELit (LString "import it from the module that declares the one you mean instead"))) (EApp (EVar "localMember") (EVar "n"))) (EVar "decls")))) (ELit (LString "")))) (arm (PVar "distinct") ((GBool (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "distinct")) (EApp (EVar "listLen") (EVar "mods"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EBinOp "/=" (EFieldAccess (EVar "d") "adName") (EVar "n")))) (EVar "decls"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound to "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and to "))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString "`"))))) (EVar "decls"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "declRemedy") (ELit (LString "import the one you mean under a name no other import binds"))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString " as <alias>"))))) (EVar "decls")))) (ELit (LString "")))) (arm (PVar "distinct") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is exported by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "distinct")))) (ELit (LString "; import it from one of them under an alias with `import <mod>.{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " as <alias>}`"))))))
(DFunDef false "ppResError" ((PCon "AmbiguousQualifiedOccurrence" (PVar "n") (PVar "imps") (PVar "decls") PWild)) (EBlock (DoLet false false (PVar "alias") (EApp (EVar "fst") (EApp (EVar "splitDotted") (EVar "n")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound through the alias `"))) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "` (importing "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "m")) (ELit (LString "`"))))) (EApp (EVar "dedup") (EVar "imps")))))) (ELit (LString ") to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "decls"))))) (ELit (LString " declarations, in "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "adModule"))) (EVar "decls"))))) (ELit (LString "; an alias does not separate the declarations it carries, so "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "declRemedy") (ELit (LString "import it under a member alias from the module that declares the one you mean"))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString " as <name>"))))) (EVar "decls")))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "AmbiguousPrivateOccurrence" (PVar "n") (PVar "subj") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is private to `"))) (EApp (EVar "$core.display") (EVar "subj"))) (ELit (LString "`, the subject of this test module, and is also exported by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; import it from only one of them, or under an alias with `import <mod>.{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " as <alias>}`"))))
(DFunDef false "ppResError" ((PCon "AmbiguousConstructor" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous constructor: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is brought into scope by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; qualify it with a module alias, `import <mod> as <alias>` then `<alias>."))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AmbiguousType" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous type: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is brought into scope by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; qualify it with a module alias, `import <mod> as <alias>` then `<alias>."))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundAuthority" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown authority `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: an authority name must be bound to its left in the same signature, such as `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String) -> <FileRead "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ">`; bind it there or write the label bare"))))
(DFunDef false "ppResError" ((PCon "UnboundSuperVariable" (PVar "iface") (PVar "v") (PVar "params") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` in the `requires` clause of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` is not one of its type parameters; a superinterface takes the parameters of the interface that requires it (here "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))) (EVar "params"))))) (ELit (LString ")"))))
(DFunDef false "ppResError" ((PCon "UnboundHeadVariable" (PVar "keyword") (PVar "name") (PVar "params") (PVar "v") PWild)) (EBlock (DoLet false false (PVar "remedy") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "declare it on the head, `")) (EApp (EVar "$core.display") (EVar "keyword"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EBinOp "++" (EVar "params") (EListLit (EVar "v"))))))) (ELit (LString " = ...`")))) (EApp (EVar "lowerTypeHelp") (EVar "v")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` is not a parameter of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundHeadRow" (PVar "keyword") (PVar "name") (PVar "params") (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect row variable `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` is not a parameter of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, so the row it ends would be read as closed; declare it on the head, `"))) (EApp (EVar "$core.display") (EVar "keyword"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EBinOp "++" (EVar "params") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " : Effect)"))))))))) (ELit (LString " = ...`, or write the row without it"))))
(DFunDef false "ppResError" ((PCon "UnboundRequireVariable" (PVar "req") (PVar "iface") (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` of `requires "))) (EApp (EVar "$core.display") (EVar "req"))) (ELit (LString "` is not in the head of this `impl "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`; a `requires` clause can only name the head's type variables"))))
(DFunDef false "ppResError" ((PCon "MisplacedAuthorityBinder" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "a named argument `(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : ...)` can only be the argument of an arrow; move it to an arrow's argument position or drop the name"))))
(DFunDef false "ppResError" ((PCon "MisplacedContext" (PCon "InsideType") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "contextPhrase") (EVar "ifaces")))) (ELit (LString " is written inside a type, where it constrains nothing; a context goes at the start of a signature, before the whole type"))))
(DFunDef false "ppResError" ((PCon "MisplacedContext" (PCon "OnAlias") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "contextPhrase") (EVar "ifaces")))) (ELit (LString " is written in a type alias, which cannot carry one: a signature that names the alias would not have it; write the context on each signature that uses the alias"))))
(DFunDef false "ppResError" ((PCon "MisplacedContext" (PCon "OnField") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "contextPhrase") (EVar "ifaces")))) (ELit (LString " is written on a constructor's field, which cannot carry one; write it on the signatures of the functions that use the field"))))
(DFunDef false "ppResError" ((PCon "AmbiguousEffect" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous effect label: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is declared by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString ", and both are in scope; name the one you mean in one import"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ","))))) (EApp (EApp (EVar "importChoices") (EVar "n")) (EVar "mods")))))) (ELit (LString " and in no other"))))
(DFunDef false "ppResError" ((PCon "AmbiguousInterface" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous interface: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is brought into scope by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; qualify it with a module alias, `import <mod> as <alias>` then `<alias>."))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "InternalExternAccess" (PVar "n") (PVar "cls") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an internal-only primitive and cannot be used outside the standard library; "))) (EApp (EVar "$core.display") (EApp (EVar "internalRemedy") (EVar "cls")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "InternalExternWrapped" (PVar "n") (PVar "mid") (PVar "member") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an internal-only primitive and cannot be used outside the standard library; the library's function for it is `"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`: add `import "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "}`"))))
(DFunDef false "ppResError" ((PCon "DuplicateInterfaceMethod" (PVar "m") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is declared by two interfaces in this module, `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; rename it in one of them"))))
(DFunDef false "ppResError" ((PCon "DuplicateMethodValue" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: this module declares it as a method of interface `"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "` and as a top-level binding; rename one of them"))))
(DFunDef false "ppResError" ((PCon "ImportOwnName" (PVar "n") PWild (PVar "own"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is imported here and also declared in this module"))) (EApp (EVar "$core.display") (EApp (EVar "ownDeclText") (EVar "own")))) (ELit (LString "; rename one of them"))))
(DFunDef false "ppResError" ((PCon "DuplicateReexport" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is re-exported here from `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "` and also from `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`, and they are two declarations; re-export one of them"))))
(DFunDef false "ppResError" ((PCon "ReassignImmutable" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot reassign `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: bindings are immutable; shadow it with `let "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...`, or make it a `Ref` and write `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " := ...`"))))
(DFunDef false "ppResError" ((PCon "AssignUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is defined here to assign to; a definition inside a block starts with `let`, as in `let "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...`"))))
(DFunDef false "ppResError" ((PCon "ForeignCall" PWild PWild (PVar "message") PWild)) (EVar "message"))
(DTypeSig false "libraryError" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "libraryError" ((PCon "AbstractCtorUnbound" (PVar "n") (PVar "m") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "` is exported abstractly by `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, so "))) (EApp (EVar "$core.display") (EApp (EVar "throughModule") (EVar "m")))) (ELit (LString "")))))
(DFunDef false "libraryError" ((PCon "AbstractCtorImport" (PVar "n") (PVar "t") (PVar "m") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly, so "))) (EApp (EVar "$core.display") (EApp (EVar "throughModule") (EVar "m")))) (ELit (LString "")))))
(DFunDef false "libraryError" ((PCon "AbstractFieldUse" (PVar "n") (PVar "t") (PVar "m") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a field of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly, so "))) (EApp (EVar "$core.display") (EApp (EVar "throughModule") (EVar "m")))) (ELit (LString "")))))
(DFunDef false "libraryError" ((PCon "NoExportedConstructors" (PVar "n") (PVar "m") PWild (PCon "Some" (PTuple PWild (PCon "DeclAbstractData"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which exports it abstractly; remove `(..)`")))))
(DFunDef false "libraryError" (PWild) (EVar "None"))
(DTypeSig false "throughModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "throughModule" ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "a value of it is made and read by the functions of `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` alone"))))
(DTypeSig true "otherPlaces" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "otherPlaces" ((PCon "Repeated" (PVar "first") (PVar "others"))) (EApp (EApp (EVar "otherPlacesOf") (EVar "first")) (EVar "others")))
(DFunDef false "otherPlaces" (PWild) (ELit (LString "")))
(DTypeSig false "otherPlacesOf" (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "String"))))
(DFunDef false "otherPlacesOf" ((PVar "first") (PVar "repeats")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "resErrorName") (EVar "first"))) (DoLet false true (PVar "linesOf") (ELam ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "repeats") (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "resErrorName") (EVar "e")) (EVar "name"))))) (EApp (EVar "filterMap") (EBinOp "<<" (EApp (EVar "map") (EVar "locLine")) (EVar "resErrorLoc")))) (EVar "unique")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "otherNames") (EVar "first")) (EVar "repeats"))) (DoLet false true (PVar "shown") (ELam ((PVar "n")) (EMatch (EApp (EVar "linesOf") (EApp (EVar "Some") (EVar "n"))) (arm (PCons (PVar "l") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` (line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString ")")))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))))) (DoLet false false (PVar "othersText") (EMatch (EVar "others") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "; the same import binds ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "someOf") (ELit (LInt 4))) (EVar "shown")) (EVar "others")))) (ELit (LString "")))))) (DoLet false false (PVar "again") (EMatch (ETuple (EApp (EVar "linesOf") (EVar "own")) (EApp (EApp (EVar "map") (EVar "locLine")) (EApp (EVar "resErrorLoc") (EVar "first")))) (arm (PTuple (PList (PVar "line")) (PCon "Some" (PVar "at"))) ((GBool (EBinOp "==" (EVar "line") (EVar "at")))) (ELit (LString ", and again on this line"))) (arm (PTuple (PVar "lines") (PVar "at")) () (EApp (EVar "againOnLines") (EApp (EApp (EVar "filterList") (ELam ((PVar "l")) (EBinOp "/=" (EApp (EVar "Some") (EVar "l")) (EVar "at")))) (EVar "lines")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "again"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "othersText"))) (ELit (LString ""))))))
(DTypeSig true "againOnLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "againOnLines" ((PList)) (ELit (LString "")))
(DFunDef false "againOnLines" ((PList (PVar "l"))) (EBinOp "++" (EBinOp "++" (ELit (LString ", and again on line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString ""))))
(DFunDef false "againOnLines" ((PVar "ls")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and again on lines ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "someOf") (ELit (LInt 3))) (EVar "intToString")) (EVar "ls")))) (ELit (LString ""))))
(DTypeSig false "someOf" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "String")))))
(DFunDef false "someOf" ((PVar "n") (PVar "show") (PVar "items")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "listLen") (EVar "items")) (EVar "n"))) (DoLet false false (PVar "shown") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 1))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "show")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "items"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))))) (EApp (EApp (EVar "map") (EVar "show")) (EVar "items")))) (DoExpr (EMatch (EApp (EVar "reverseL") (EVar "shown")) (arm (PCons (PVar "lastItem") (PAs "earlier" (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "reverseL") (EVar "earlier"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "lastItem"))) (ELit (LString "")))) (arm PWild () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "shown")))))))
(DTypeSig true "resErrorCode" (TyFun (TyCon "ResError") (TyCon "DiagCode")))
(DFunDef false "resErrorCode" ((PCon "UnboundVariable" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableExported" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableRenamed" PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableIsModule" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorCode") (EVar "e")))
(DFunDef false "resErrorCode" ((PCon "TypeAsValue" PWild (PVar "inPattern") PWild)) (EIf (EVar "inPattern") (EVar "RUnknownCtor") (EVar "RUnbound")))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableIsField" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableIsUnimportedModule" PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundQualifiedElsewhere" PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundQualifiedMember" PWild PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "TypeAsQualifier" PWild PWild (PVar "inPattern") PWild)) (EIf (EVar "inPattern") (EVar "RUnknownCtor") (EVar "RUnbound")))
(DFunDef false "resErrorCode" ((PCon "UnknownConstructor" PWild PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "UnknownType" PWild PWild PWild)) (EVar "RUnknownType"))
(DFunDef false "resErrorCode" ((PCon "UnknownTypeExported" PWild PWild PWild)) (EVar "RUnknownType"))
(DFunDef false "resErrorCode" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorCode") (EVar "e")))
(DFunDef false "resErrorCode" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorCode") (EVar "e")))
(DFunDef false "resErrorCode" ((PCon "InterfaceAsType" PWild PWild PWild)) (EVar "RUnknownType"))
(DFunDef false "resErrorCode" ((PCon "UnknownEffect" PWild PWild)) (EVar "RUnknownEffect"))
(DFunDef false "resErrorCode" ((PCon "UnknownField" PWild PWild PWild)) (EVar "RUnknownField"))
(DFunDef false "resErrorCode" ((PCon "FieldNotInRecord" PWild PWild PWild PWild)) (EVar "RFieldNotInRecord"))
(DFunDef false "resErrorCode" ((PCon "UpdateOfPositionalCtor" PWild PWild)) (EVar "RFieldNotInRecord"))
(DFunDef false "resErrorCode" ((PCon "PatternOfPositionalCtor" PWild PWild PWild)) (EVar "RUnknownField"))
(DFunDef false "resErrorCode" ((PCon "DuplicateDefinition" PWild PWild PWild)) (EVar "RDuplicateDef"))
(DFunDef false "resErrorCode" ((PCon "UnknownInterface" PWild PWild)) (EVar "RUnknownInterface"))
(DFunDef false "resErrorCode" ((PCon "TypeAsInterface" PWild PWild)) (EVar "RUnknownInterface"))
(DFunDef false "resErrorCode" ((PCon "MethodNotInInterface" PWild PWild PWild)) (EVar "RMethodNotInInterface"))
(DFunDef false "resErrorCode" ((PCon "ExternWithBody" PWild PWild)) (EVar "RExternWithBody"))
(DFunDef false "resErrorCode" ((PCon "PrivateNameAccess" PWild PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "PrivateNameElsewhere" PWild PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "UnexportedName" PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "PreludeNameImport" PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "PreludeNameMeant" PWild PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "NoExportedConstructors" PWild PWild PWild PWild)) (EVar "RNoExportedCtors"))
(DFunDef false "resErrorCode" ((PCon "NewtypeCtorNotExported" PWild PWild PWild)) (EVar "RNewtypeCtorPrivate"))
(DFunDef false "resErrorCode" ((PCon "PrivilegedReexport" PWild PWild PWild)) (EVar "RPrivilegedReexport"))
(DFunDef false "resErrorCode" ((PCon "SettledConstructors" PWild PWild PWild PWild)) (EVar "RNoExportedCtors"))
(DFunDef false "resErrorCode" ((PCon "BareCtorImport" PWild PWild PWild PWild)) (EVar "RBareCtorImport"))
(DFunDef false "resErrorCode" ((PCon "AbstractCtorImport" PWild PWild PWild PWild)) (EVar "RAbstractCtorImport"))
(DFunDef false "resErrorCode" ((PCon "AbstractFieldUse" PWild PWild PWild PWild)) (EVar "RUnknownField"))
(DFunDef false "resErrorCode" ((PCon "TypeOnlyCtor" PWild PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "NewtypeCtorUnbound" PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "AbstractCtorUnbound" PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "CtorTypeNotImported" PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "EffectLabelNoMembers" PWild PWild PWild)) (EVar "REffectLabelNoMembers"))
(DFunDef false "resErrorCode" ((PCon "UnknownModule" PWild PWild)) (EVar "RUnknownModule"))
(DFunDef false "resErrorCode" ((PCon "NonRecursiveValueLet" PWild PWild)) (EVar "RNonrecValueLet"))
(DFunDef false "resErrorCode" ((PCon "DuplicateBinding" PWild PWild)) (EVar "RDuplicateBinding"))
(DFunDef false "resErrorCode" ((PCon "DuplicateValueBinding" PWild PWild)) (EVar "RDupBinding"))
(DFunDef false "resErrorCode" ((PCon "ClauseArityMismatch" PWild PWild PWild PWild)) (EVar "RClauseArity"))
(DFunDef false "resErrorCode" ((PCon "DuplicateSignature" PWild PWild PWild)) (EVar "RDuplicateSignature"))
(DFunDef false "resErrorCode" ((PCon "OrphanSignature" PWild PWild PWild)) (EVar "ROrphanSignature"))
(DFunDef false "resErrorCode" ((PCon "DefaultWithoutSignature" PWild PWild PWild)) (EVar "RDefaultWithoutSignature"))
(DFunDef false "resErrorCode" ((PCon "DuplicateBinder" PWild PWild PWild)) (EVar "RDupBinder"))
(DFunDef false "resErrorCode" ((PCon "AsPatternMisplaced" PWild)) (EVar "RAsPatternMisplaced"))
(DFunDef false "resErrorCode" ((PCon "OrPatternMisplaced" PWild)) (EVar "ROrPatternMisplaced"))
(DFunDef false "resErrorCode" ((PCon "OrPatternBinders" PWild PWild PWild PWild)) (EVar "ROrPatternBinders"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousOccurrence" PWild PWild PWild PWild)) (EVar "RAmbiguousOccurrence"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousPrivateOccurrence" PWild PWild PWild PWild)) (EVar "RAmbiguousOccurrence"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousQualifiedOccurrence" PWild PWild PWild PWild)) (EVar "RAmbiguousOccurrence"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousConstructor" PWild PWild PWild)) (EVar "RAmbiguousCtor"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousType" PWild PWild PWild)) (EVar "RAmbiguousType"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousInterface" PWild PWild PWild)) (EVar "RAmbiguousInterface"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousEffect" PWild PWild PWild)) (EVar "RAmbiguousEffect"))
(DFunDef false "resErrorCode" ((PCon "UnboundAuthority" PWild PWild)) (EVar "RUnboundAuthority"))
(DFunDef false "resErrorCode" ((PCon "UnboundSuperVariable" PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "UnboundHeadVariable" PWild PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "UnboundHeadRow" PWild PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "UnboundRequireVariable" PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "MisplacedAuthorityBinder" PWild PWild)) (EVar "RMisplacedAuthorityBinder"))
(DFunDef false "resErrorCode" ((PCon "MisplacedContext" PWild PWild PWild)) (EVar "RMisplacedContext"))
(DFunDef false "resErrorCode" ((PCon "InternalExternAccess" PWild PWild PWild)) (EVar "RInternalExtern"))
(DFunDef false "resErrorCode" ((PCon "InternalExternWrapped" PWild PWild PWild PWild)) (EVar "RInternalExtern"))
(DFunDef false "resErrorCode" ((PCon "ReassignImmutable" PWild PWild)) (EVar "RImmutableAssign"))
(DFunDef false "resErrorCode" ((PCon "AssignUnbound" PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "ForeignCall" PWild (PVar "isUnbound") PWild PWild)) (EIf (EVar "isUnbound") (EVar "RUnbound") (EVar "TNotAFunction")))
(DFunDef false "resErrorCode" ((PCon "DuplicateInterfaceMethod" PWild PWild PWild PWild)) (EVar "RDuplicateIfaceMethod"))
(DFunDef false "resErrorCode" ((PCon "DuplicateMethodValue" PWild PWild PWild)) (EVar "RDuplicateMethodValue"))
(DFunDef false "resErrorCode" ((PCon "ImportOwnName" PWild PWild PWild)) (EVar "RImportOwnName"))
(DFunDef false "resErrorCode" ((PCon "DuplicateReexport" PWild PWild PWild PWild)) (EVar "RDuplicateReexport"))
(DTypeSig false "ambigModPhrase" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "ambigModPhrase" ((PCons (PVar "a") (PCons (PVar "b") (PList)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "both `")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`"))))
(DFunDef false "ambigModPhrase" ((PVar "mods")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "m")) (ELit (LString "`"))))) (EVar "mods"))))
(DTypeSig false "declRemedy" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "AmbigDecl")) (TyCon "String")))))
(DFunDef false "declRemedy" ((PVar "lead") (PVar "member") (PVar "decls")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EVar "member") (EFieldAccess (EVar "d") "adName")))) (ELit (LString "}`"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "adAlone"))) (EVar "decls")))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString "` declares a `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adName"))) (ELit (LString "` and also re-exports another, which no import of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString "` separates"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EFieldAccess (EVar "d") "adAlone")))) (EVar "decls")))) (DoLet false false (PVar "named") (EMatch (EVar "imports") (arm (PList) () (ELit (LString "no import names one of them alone"))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " or "))) (EVar "imports")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EBinOp "::" (EVar "named") (EVar "shared"))))))
(DTypeSig false "localMember" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "localMember" ((PVar "n") (PVar "d")) (EIf (EBinOp "==" (EVar "d") (EVar "n")) (EVar "d") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))
(DTypeSig false "ownDeclText" (TyFun (TyApp (TyCon "Option") (TyCon "OwnDecl")) (TyCon "String")))
(DFunDef false "ownDeclText" ((PCon "None")) (ELit (LString "")))
(DFunDef false "ownDeclText" ((PCon "Some" (PCon "OwnValue" (PVar "l")))) (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "intToString") (EVar "l"))))
(DFunDef false "ownDeclText" ((PCon "Some" (PCon "OwnType" (PVar "l")))) (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "intToString") (EVar "l"))))
(DFunDef false "ownDeclText" ((PCon "Some" (PCon "OwnCtorOf" (PVar "t") (PVar "l")))) (EBlock (DoLet false false (PVar "decl") (EApp (EVar "backticked") (EBinOp "++" (ELit (LString "data ")) (EVar "t")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", by ")) (EApp (EVar "$core.display") (EVar "decl"))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "foreign_names") ((mem "foreignCtorAliases" false) (mem "foreignValueAliases" false) (mem "haskellCtorAliases" false) (mem "haskellTypeAliases" false) (mem "haskellValueAliases" false) (mem "lowerTypeHelp" false) (mem "suggestionNote" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "locLine" false) (mem "Loc" true) (mem "Ns" true))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "spellingNs" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "TypeDeclKind" true))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtInEffects" false) (mem "builtinTypeNames" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "AmbigDecl" true) (mem "ErrorContext" true) (mem "ModuleMember" true) (mem "ResError" true) (mem "OwnDecl" true) (mem "resErrorDidYouMean" false) (mem "resErrorName" false) (mem "mistakeOf" false) (mem "resErrorLoc" false) (mem "ContextPlace" true) (mem "locKey" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true))))
(DTypeSig true "resErrorHelp" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "resErrorHelp" ((PVar "e")) (EMatch (EApp (EVar "resErrorDidYouMean") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "bad") (PVar "sug"))) () (EBlock (DoLet false false (PVar "advice") (EApp (EApp (EApp (EVar "resSuggestionAdvice") (EApp (EVar "mistakeOf") (EVar "e"))) (EVar "bad")) (EVar "sug"))) (DoLet false false (PVar "separator") (EIf (EBinOp "==" (EVar "advice") (ELit (LString ""))) (ELit (LString " ")) (ELit (LString "; ")))) (DoLet false false (PVar "note") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "separator") (EVar "$sec$s")))) (EApp (EApp (EVar "suggestionNote") (EApp (EVar "dottedBare") (EVar "bad"))) (EApp (EVar "dottedBare") (EVar "sug")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "`?"))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "resImportHelp") (EVar "e")))))
(DTypeSig false "resImportHelp" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "resImportHelp" ((PCon "UnboundVariableExported" (PVar "n") (PVar "ms") PWild)) (EApp (EApp (EVar "importHelp") (EListLit (EVar "n"))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "UnknownTypeExported" (PVar "n") (PVar "ms") PWild)) (EApp (EApp (EVar "importHelp") (EListLit (EVar "n"))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "Repeated" (PAs "first" (PCon "UnboundVariableExported" (PVar "n") (PVar "ms") PWild)) (PVar "others"))) (EApp (EApp (EVar "importHelp") (EBinOp "::" (EVar "n") (EApp (EApp (EVar "otherNames") (EVar "first")) (EVar "others")))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "Repeated" (PAs "first" (PCon "UnknownTypeExported" (PVar "n") (PVar "ms") PWild)) (PVar "others"))) (EApp (EApp (EVar "importHelp") (EBinOp "::" (EVar "n") (EApp (EApp (EVar "otherNames") (EVar "first")) (EVar "others")))) (EVar "ms")))
(DFunDef false "resImportHelp" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resImportHelp") (EVar "e")))
(DFunDef false "resImportHelp" ((PCon "Within" (PCon "CalledElsewhere" (PVar "call")) PWild)) (EApp (EVar "Some") (EVar "call")))
(DFunDef false "resImportHelp" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resImportHelp") (EVar "e")))
(DFunDef false "resImportHelp" ((PCon "UnboundQualifier" (PVar "q") (PVar "ms") PWild)) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isImportSpelling")) (EVar "ms")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EBlock (DoLet false false (PVar "choices") (EApp (EVar "orChoices") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EVar "backticked") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (EVar "importable")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ", which binds the qualifier `"))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "`")))))))))
(DFunDef false "resImportHelp" ((PCon "UnboundVariableIsField" (PVar "n") (PVar "owner") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a field of `"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`, and a field is read from its record, as in `x."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))))
(DFunDef false "resImportHelp" ((PCon "UnknownField" PWild (PVar "help") PWild)) (EVar "help"))
(DFunDef false "resImportHelp" ((PCon "FieldNotInRecord" PWild PWild (PVar "help") PWild)) (EVar "help"))
(DFunDef false "resImportHelp" ((PCon "UnknownType" (PLit (LString "IO")) PWild (PCon "None"))) (EApp (EVar "Some") (ELit (LString "`IO` is an effect, written in angle brackets before the result type, as in `String -> <IO> Unit`"))))
(DFunDef false "resImportHelp" ((PCon "UnknownEffect" (PVar "n") PWild)) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "builtinTypeNames")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, and a type's arguments follow its name with a space, as in `List "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString "Mut"))) (EBinOp "/=" (EVar "n") (ELit (LString "Panic")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the built-in labels are ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "builtInEffects")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "resImportHelp" ((PCon "InterfaceAsType" (PVar "n") (PVar "iface") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` is an interface, not a type"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "haskellNote") (EVar "n")) (EVar "iface")))) (ELit (LString ": write a type variable and constrain it, as in `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " a => …`")))))
(DFunDef false "resImportHelp" ((PCon "CtorTypeNotImported" PWild (PVar "homes") PWild)) (EMatch (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "isImportSpelling") (EVar "fst"))) (EVar "homes")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EMethodRef "map") (EVar "ctorImport")) (EVar "importable"))))) (ELit (LString "")))))))
(DFunDef false "resImportHelp" ((PCon "PrivateNameElsewhere" (PVar "n") PWild (PVar "ms") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is exported by ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EApp (EApp (EMethodRef "filter") (EVar "isImportSpelling")) (EVar "ms")))))) (ELit (LString ": write "))) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ""))))) (EApp (EApp (EVar "importChoices") (EVar "n")) (EVar "ms"))))
(DFunDef false "resImportHelp" (PWild) (EVar "None"))
(DTypeSig false "importHelp" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "importHelp" ((PVar "names") (PVar "ms")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "preludeNameNote")) (EVar "names"))))) (ELit (LString ""))))) (EApp (EApp (EVar "importChoices") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names"))) (EVar "ms"))))
(DTypeSig false "otherNames" (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "otherNames" ((PVar "first") (PVar "others")) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "Some") (EVar "n")) (EApp (EVar "resErrorName") (EVar "first"))))) (EApp (EApp (EMethodRef "filterMap") (EVar "resErrorName")) (EVar "others")))))
(DTypeSig true "repeatsOf" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyTuple (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "repeatsOf" ((PAs "e" (PCon "Repeated" (PVar "first") (PVar "others")))) (EBlock (DoLet false false (PVar "shared") (EMatch (EVar "first") (arm (POr (PCon "UnboundVariableExported" PWild PWild PWild) (PCon "UnknownTypeExported" PWild PWild PWild)) () (EApp (EVar "resErrorHelp") (EVar "e"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EMethodRef "orElse") (EVar "shared")) (EApp (EVar "resErrorHelp") (EVar "o")))))) (EVar "others")))))
(DFunDef false "repeatsOf" (PWild) (EListLit))
(DTypeSig true "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EMatch (EApp (EVar "resErrorHelp") (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "e")))) (ELit (LString "\n  help: "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "ppResError") (EVar "e")))))
(DTypeSig false "resSuggestionAdvice" (TyFun (TyCon "ResError") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "resSuggestionAdvice" ((PCon "UnboundVariableRenamed" PWild PWild (PVar "ms") PWild) PWild (PVar "sug")) (EBlock (DoLet false false (PVar "choices") (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "spellingNs") (EVar "sug")) (EVar "NsCtor")) (EApp (EApp (EVar "S.contains") (ELit (LString "."))) (EVar "sug"))) (EApp (EVar "moduleImportChoices") (EVar "ms")) (EApp (EApp (EVar "importChoices") (EVar "sug")) (EVar "ms")))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString " add ")) (EVar "$sec$s")))) (EVar "choices"))))))
(DFunDef false "resSuggestionAdvice" ((PCon "UnboundVariable" PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "UnknownConstructor" PWild PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "UnknownType" PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "PrivateNameAccess" PWild PWild PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" ((PCon "UnknownInterface" PWild PWild) (PVar "bad") (PVar "sug")) (EApp (EApp (EVar "haskellNote") (EVar "bad")) (EVar "sug")))
(DFunDef false "resSuggestionAdvice" (PWild PWild PWild) (ELit (LString "")))
(DTypeSig false "typeAsQualifierText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "typeAsQualifierText" ((PVar "written") (PVar "q") (PVar "member") (PVar "inPattern")) (EBlock (DoLet false false (PVar "what") (EIf (EVar "inPattern") (ELit (LString "unknown constructor")) (ELit (LString "unbound variable")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "` is a type, not a module; write `"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` alone"))))))
(DTypeSig false "contextPhrase" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "contextPhrase" ((PVar "ifaces")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "`"))))) (EVar "ifaces"))))) (ELit (LString " context"))))
(DTypeSig false "ctorImport" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "ctorImport" ((PTuple (PVar "m") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "(..)}`"))))
(DTypeSig false "renderBinderSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderBinderSet" ((PList)) (ELit (LString "no names")))
(DFunDef false "renderBinderSet" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "`"))))) (EVar "xs"))))
(DTypeSig true "dottedBare" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dottedBare" ((PVar "n")) (EApp (EVar "snd") (EApp (EVar "splitDotted") (EVar "n"))))
(DTypeSig false "splitDotted" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitDotted" ((PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "a") (PVar "bare")) () (ETuple (EVar "a") (EVar "bare"))) (arm PWild () (ETuple (ELit (LString "")) (EVar "n")))))
(DTypeSig false "preludeNameNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeNameNote" ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases"))) (arm (PCon "Some" (PVar "sug")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; or write `")) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "`, the prelude's name for what other languages call `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "isHaskellAliasPair" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isHaskellAliasPair" ((PVar "bad") (PVar "sug")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "haskellTypeAliases"))) (EVar "sug")) (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "haskellValueAliases"))) (EVar "sug"))) (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "haskellCtorAliases"))) (EVar "sug"))))
(DTypeSig false "optStrEq" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "optStrEq" ((PCon "Some" (PVar "x")) (PVar "sug")) (EBinOp "==" (EVar "x") (EVar "sug")))
(DFunDef false "optStrEq" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "haskellNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellNote" ((PVar "bad") (PVar "sug")) (EIf (EApp (EApp (EVar "isHaskellAliasPair") (EVar "bad")) (EVar "sug")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (Haskell's `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is `"))) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "` in Medaka)"))) (EIf (EApp (EApp (EVar "optStrEq") (EApp (EApp (EVar "lookupAssoc") (EVar "bad")) (EVar "foreignCtorAliases"))) (EVar "sug")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (Rust's `Ordering::")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is the `Ordering` constructor `"))) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "` in Medaka)"))) (ELit (LString "")))))
(DTypeSig false "placeholderNote" (TyCon "String"))
(DFunDef false "placeholderNote" () (ELit (LString "`_` stands only for the missing right operand of an operator section, as in `(2 * _)`; for a missing left operand put the operator first, as in `(* 2)`, and anywhere else write a lambda, `x => ...`")))
(DTypeSig true "foreignKeywordNotes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignKeywordNotes" () (EListLit (ETuple (ELit (LString "while")) (ELit (LString "Medaka has no `while`; write a recursive function"))) (ETuple (ELit (LString "return")) (ELit (LString "a body's value is its last expression, so drop `return`; inside a `do` block write `pure`"))) (ETuple (ELit (LString "null")) (EVar "noNullNote")) (ETuple (ELit (LString "nil")) (EVar "noNullNote")) (ETuple (ELit (LString "undefined")) (ELit (LString "there is no undefined value; stop the program with `panic \"...\"`, or return an `Option`"))) (ETuple (ELit (LString "try")) (EVar "noExceptionsNote")) (ETuple (ELit (LString "catch")) (EVar "noExceptionsNote")) (ETuple (ELit (LString "raise")) (EVar "raiseNote")) (ETuple (ELit (LString "throw")) (EVar "raiseNote")) (ETuple (ELit (LString "is")) (ELit (LString "compare with `==`, or take an `Option` apart with `match`"))) (ETuple (ELit (LString "console")) (ELit (LString "print a line with `println`"))) (ETuple (ELit (LString "printf")) (EVar "interpolationNote")) (ETuple (ELit (LString "sprintf")) (EVar "interpolationNote")) (ETuple (ELit (LString "format")) (EVar "interpolationNote")) (ETuple (ELit (LString "switch")) (ELit (LString "Medaka has no `switch`; write `match e` with indented `pattern => body` arms"))) (ETuple (ELit (LString "new")) (ELit (LString "Medaka has no `new`; a value is built by its constructor, as in `Point 1 2`"))) (ETuple (ELit (LString "self")) (ELit (LString "a method's value is a parameter of its own, as in `area s = ...`"))) (ETuple (ELit (LString "this")) (ELit (LString "a method's value is a parameter of its own, as in `area s = ...`"))) (ETuple (ELit (LString "await")) (ELit (LString "a call does its I/O where it stands and returns its result, so drop `await`; `import async.{await}` is for a started `Task`"))) (ETuple (ELit (LString "assert")) (ELit (LString "stop the program on a failed check with `if not cond then panic \"...\"`, or write a `test`")))))
(DTypeSig false "noNullNote" (TyCon "String"))
(DFunDef false "noNullNote" () (ELit (LString "Medaka has no null; a value that may be missing is an `Option`, `None` or `Some x`, and a container is tested with `isEmpty`")))
(DTypeSig false "noExceptionsNote" (TyCon "String"))
(DFunDef false "noExceptionsNote" () (ELit (LString "Medaka has no exceptions; a function that can fail returns a `Result`, and its caller matches on `Ok` and `Err`")))
(DTypeSig false "raiseNote" (TyCon "String"))
(DFunDef false "raiseNote" () (ELit (LString "Medaka has no exceptions; return `Err e` for a failure the caller handles, or stop the program with `panic \"...\"`")))
(DTypeSig false "interpolationNote" (TyCon "String"))
(DFunDef false "interpolationNote" () (ELit (LString "a value goes into a string by interpolation, as in `\"total: \\{n}\"`")))
(DTypeSig true "dedupResErrors" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "dedupResErrors" ((PVar "es")) (EApp (EApp (EVar "dedupBy") (EVar "resErrorDedupKey")) (EVar "es")))
(DTypeSig false "resErrorDedupKey" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorDedupKey" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resErrorCode") (EVar "e")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "e")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "locKey") (EApp (EVar "resErrorLoc") (EVar "e"))))) (ELit (LString ""))))
(DTypeSig false "backticked" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "backticked" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "s")) (ELit (LString "`"))))
(DTypeSig false "moduleImportChoices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleImportChoices" ((PVar "ms")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isImportSpelling")) (EVar "ms")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EApp (EVar "Some") (EApp (EVar "orChoices") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))) (EVar "importable")))))))
(DTypeSig false "importChoices" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "importChoices" ((PVar "n") (PVar "ms")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isImportSpelling")) (EVar "ms")) (arm (PList) () (EVar "None")) (arm (PVar "importable") () (EApp (EVar "Some") (EApp (EVar "orChoices") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "}`"))))) (EVar "importable")))))))
(DTypeSig false "isImportSpelling" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSpelling" ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "/"))) (EVar "m"))))
(DTypeSig true "spellImports" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnboundVariableExported" (PVar "n") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "Within" (PVar "c") (PVar "e"))) (EApp (EApp (EVar "Within") (EVar "c")) (EApp (EApp (EVar "spellImports") (EVar "spellingOf")) (EVar "e"))))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnboundVariableRenamed" (PVar "n") (PVar "sug") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "UnboundVariableRenamed") (EVar "n")) (EVar "sug")) (EApp (EApp (EMethodRef "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnknownTypeExported" (PVar "n") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "UnboundQualifier" (PVar "q") (PVar "ms") (PVar "e"))) (EApp (EApp (EApp (EVar "UnboundQualifier") (EVar "q")) (EApp (EApp (EMethodRef "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "e")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "Repeated" (PVar "e") (PVar "places"))) (EApp (EApp (EVar "Repeated") (EApp (EApp (EVar "spellImports") (EVar "spellingOf")) (EVar "e"))) (EVar "places")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "PrivateNameElsewhere" (PVar "n") (PVar "m") (PVar "ms") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "PrivateNameElsewhere") (EVar "n")) (EVar "m")) (EApp (EApp (EMethodRef "map") (EVar "spellingOf")) (EVar "ms"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "CtorTypeNotImported" (PVar "n") (PVar "homes") (PVar "l"))) (EApp (EApp (EApp (EVar "CtorTypeNotImported") (EVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "t"))) (ETuple (EApp (EVar "spellingOf") (EVar "m")) (EVar "t")))) (EVar "homes"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "TypeOnlyCtor" (PVar "n") (PVar "t") (PVar "m") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "TypeOnlyCtor") (EVar "n")) (EVar "t")) (EApp (EVar "spellingOf") (EVar "m"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "BareCtorImport" (PVar "n") (PVar "t") (PVar "homes") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "BareCtorImport") (EVar "n")) (EVar "t")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "d"))) (ETuple (EVar "m") (EApp (EVar "spellingOf") (EVar "d"))))) (EVar "homes"))) (EVar "l")))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "NoExportedConstructors" (PVar "n") (PVar "m") (PVar "l") (PCon "Some" (PTuple (PVar "d") (PCon "DeclData"))))) (EApp (EApp (EApp (EApp (EVar "NoExportedConstructors") (EVar "n")) (EVar "m")) (EVar "l")) (EApp (EVar "Some") (ETuple (EApp (EVar "spellingOf") (EVar "d")) (EVar "DeclData")))))
(DFunDef false "spellImports" ((PVar "spellingOf") (PCon "SettledConstructors" (PVar "n") (PVar "m") (PVar "d") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "SettledConstructors") (EVar "n")) (EVar "m")) (EApp (EVar "spellingOf") (EVar "d"))) (EVar "l")))
(DFunDef false "spellImports" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "orChoices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "orChoices" ((PVar "choices")) (EMatch (EApp (EVar "reverseL") (EVar "choices")) (arm (PList) () (ELit (LString ""))) (arm (PList (PVar "only")) () (EVar "only")) (arm (PCons (PVar "lastChoice") (PVar "earlier")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "reverseL") (EVar "earlier"))))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EVar "lastChoice"))) (ELit (LString ""))))))
(DTypeSig false "internalRemedy" (TyFun (TyCon "TrustClass") (TyCon "String")))
(DFunDef false "internalRemedy" ((PCon "TrustOwnProject")) (ELit (LString "add `allow-internal = true` to the project's `medaka.toml`")))
(DFunDef false "internalRemedy" ((PCon "TrustDependency")) (ELit (LString "a dependency's module is never allowed an internal primitive, whatever its own `medaka.toml` says")))
(DFunDef false "internalRemedy" ((PCon "TrustNoProject")) (ELit (LString "add a `medaka.toml` with `allow-internal = true` next to the file")))
(DFunDef false "internalRemedy" ((PCon "TrustWorkingDirectory")) (ELit (LString "add a `medaka.toml` with `allow-internal = true` to the working directory")))
(DFunDef false "internalRemedy" ((PCon "TrustNoFile")) (ELit (LString "a program text with no file is never allowed an internal primitive")))
(DFunDef false "internalRemedy" ((PCon "TrustHeld")) (ELit (LString "a program held to a policy or read for its manifest is never allowed one by its own `medaka.toml`")))
(DTypeSig false "newtypeCtorRemedy" (TyCon "String"))
(DFunDef false "newtypeCtorRemedy" () (ELit (LString "a `newtype` constructor is always module-private; expose it with an accessor function")))
(DTypeSig false "withheldCtorRemedy" (TyFun (TyCon "TypeDeclKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclNewtype") PWild PWild) (EVar "newtypeCtorRemedy"))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclAbstractData") (PVar "t") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` is exported abstractly by `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`; declare it a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`"))))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclAlias") (PVar "t") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` is a `type` alias declared in `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "` and has no constructors"))))
(DFunDef false "withheldCtorRemedy" ((PCon "DeclData") (PVar "t") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `import ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "(..)}`"))))
(DTypeSig true "ppResError" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "ppResError" ((PCon "UnboundVariable" (PLit (LString "_")) PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `_`: ")) (EApp (EVar "$core.display") (EVar "placeholderNote"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "UnboundVariable" (PVar "n") PWild (PVar "s"))) (EMatch (EVar "s") (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "foreignKeywordNotes")) (arm (PCon "Some" (PVar "note")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))))))
(DFunDef false "ppResError" ((PCon "Within" (PCon "InLibrary") (PVar "e"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "ppResError") (EVar "e")))) (EApp (EVar "libraryError") (EVar "e"))))
(DFunDef false "ppResError" ((PCon "Within" (PCon "ColonPath") (PCon "TypeAsQualifier" (PVar "q") (PVar "member") (PVar "inPattern") PWild))) (EApp (EApp (EApp (EApp (EVar "typeAsQualifierText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))) (EVar "q")) (EVar "member")) (EVar "inPattern")))
(DFunDef false "ppResError" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "ppResError") (EVar "e")))
(DFunDef false "ppResError" ((PCon "TypeAsValue" (PVar "n") (PVar "inPattern") PWild)) (EBlock (DoLet false false (PVar "what") (EIf (EVar "inPattern") (ELit (LString "unknown constructor")) (ELit (LString "unbound variable")))) (DoLet false false (PVar "spelling") (EIf (EBinOp "==" (EVar "n") (ELit (LString "Unit"))) (ELit (LString "; its value is written `()`")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, not a value"))) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundVariableExported" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableRenamed" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsModule" (PVar "n") (PVar "member") PWild)) (EBlock (DoLet false false (PVar "advice") (EMatch (EVar "member") (arm (POr (PCon "QualifiedMember" (PVar "name")) (PCon "ScopedMember" (PVar "name"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))) (arm (PCon "NoMember") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a name of it is written `")) (EApp (EVar "$core.display") (EApp (EVar "moduleQualifier") (EVar "n")))) (ELit (LString ".name`, or bound by `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".{name}`")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an imported module, not a value; "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsField" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") PWild (PCon "ScopedMember" (PVar "name")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a module, not a value, and does not define `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; write `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` alone"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") PWild (PCon "QualifiedMember" (PVar "name")) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a module this file does not import; write `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, or `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "name")))) (ELit (LString "}` to bind the name alone"))))
(DFunDef false "ppResError" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") (PVar "ms") (PCon "NoMember") PWild)) (EBlock (DoLet false false (PVar "valueNote") (EMatch (EVar "ms") (arm (PList) () (ELit (LString ""))) (arm PWild () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; for a value named `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, add "))) (EVar "$sec$s")))) (EApp (EApp (EVar "importChoices") (EVar "n")) (EVar "ms"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a module this file does not import; write `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EApp (EVar "moduleQualifier") (EVar "n")))) (ELit (LString ".name`, or `import "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".{name}` to bind a name of it"))) (EApp (EVar "$core.display") (EVar "valueNote"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundQualifiedElsewhere" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: the module that `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` names does not define `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; write `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "` unqualified"))))
(DFunDef false "ppResError" ((PCon "UnboundQualifiedMember" (PVar "n") (PVar "m") (PVar "b") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") (PVar "inPattern") PWild)) (EApp (EApp (EApp (EApp (EVar "typeAsQualifierText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))) (EVar "q")) (EVar "member")) (EVar "inPattern")))
(DFunDef false "ppResError" ((PCon "UnknownConstructor" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnknownTypeExported" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown type `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "ppResError") (EVar "e")))
(DFunDef false "ppResError" ((PAs "e" (PCon "Repeated" (PVar "first") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "first")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherPlaces") (EVar "e")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown type `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "InterfaceAsType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown type `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnknownEffect" (PVar "n") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "Mut"))) (EBinOp "==" (EVar "n") (ELit (LString "Panic")))) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown effect `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: the `Mut` and `Panic` purity labels were removed; delete the annotation"))) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown effect `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`")))))
(DFunDef false "ppResError" ((PCon "UnknownField" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown field `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "FieldNotInRecord" (PVar "f") (PVar "r") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UpdateOfPositionalCtor" (PVar "c") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` has no named fields, so `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " { … | … }` has nothing to update; to apply `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` to an updated record, put the update in parentheses: `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " ({ … | … })`"))))
(DFunDef false "ppResError" ((PCon "PatternOfPositionalCtor" (PVar "c") (PVar "fields") PWild)) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "fields")) (ELit (LInt 1))) (ELit (LString "field")) (ELit (LString "fields")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "fields")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown ")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` has no named fields; for a record inside `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "`, write that record's own pattern in parentheses, as in `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " (Point { x, y })`"))))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "built-in type")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a built-in type; rename the declaration"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "built-in constructor")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a built-in constructor; rename the constructor"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "prelude constructor")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a prelude constructor, and a program's constructor cannot reuse its name; rename the constructor"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PLit (LString "prelude interface")) (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a prelude interface, and a program's interface cannot share its name; rename the interface"))))
(DFunDef false "ppResError" ((PCon "DuplicateDefinition" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; rename this "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "UnknownInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown interface `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "TypeAsInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type, not an interface: in a type, `=>` follows a constraint. To annotate a lambda's parameter, put the parameter in parentheses: `(x : T) => body`"))))
(DFunDef false "ppResError" ((PCon "MethodNotInInterface" (PVar "m") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "` has no method `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "ExternWithBody" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "extern `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` must not have a body"))))
(DFunDef false "ppResError" ((PCon "PrivateNameAccess" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "PrivateNameElsewhere" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnexportedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is declared there without `export`; add `export` to its declaration to import it"))))
(DFunDef false "ppResError" ((PCon "PreludeNameMeant" (PVar "n") (PVar "sug") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: it is `"))) (EApp (EVar "$core.display") (EVar "sug"))) (ELit (LString "` in Medaka, which is in the prelude and needs no import"))))
(DFunDef false "ppResError" ((PCon "PreludeNameImport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` has no export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is in the prelude, so every module has it without an import; delete it from this import"))))
(DFunDef false "ppResError" ((PCon "NoExportedConstructors" (PVar "n") (PVar "m") PWild (PVar "via"))) (EMatch (EVar "via") (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclData"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which re-exports it without `(..)`; remove `(..)` or write `export import "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "(..)}` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`")))) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclAbstractData"))) ((GBool (EBinOp "==" (EVar "d") (EVar "m")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which exports it abstractly; remove `(..)` or declare `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`")))) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclAlias"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclAlias")) (EVar "n")) (EVar "d")))) (ELit (LString "; remove `(..)`")))) (arm (PCon "Some" (PTuple (PVar "d") (PVar "kind"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "kind")) (EVar "n")) (EVar "d")))) (ELit (LString ", or remove `(..)`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`; remove `(..)`"))))))
(DFunDef false "ppResError" ((PCon "NewtypeCtorNotExported" (PVar "n") (PVar "_m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors: "))) (EApp (EVar "$core.display") (EVar "newtypeCtorRemedy"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "SettledConstructors" (PVar "n") (PVar "m") (PVar "d") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, whose own constructors hide them; remove `(..)`, or "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclData")) (EVar "n")) (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "BareCtorImport" (PVar "n") (PVar "t") (PCon "Some" (PTuple (PVar "m") (PVar "d"))) PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of the type `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`, which `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` does not export; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclData")) (EVar "t")) (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "BareCtorImport" (PVar "n") (PVar "t") (PCon "None") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`; import it as `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "(..)`"))))
(DFunDef false "ppResError" ((PCon "TypeOnlyCtor" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: importing the type `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` without `(..)` binds none of its constructors; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclData")) (EVar "t")) (EVar "m")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "NewtypeCtorUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "newtypeCtorRemedy"))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "AbstractCtorUnbound" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "withheldCtorRemedy") (EVar "DeclAbstractData")) (EApp (EVar "dottedBare") (EVar "n"))) (EVar "m")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "CtorTypeNotImported" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AbstractFieldUse" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a field of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly; declare `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AbstractCtorImport" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly; declare `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "` a `public export data` in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "PrivilegedReexport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` does not export `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, and its test sibling may import it but not re-export it; drop `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` from this `export import` or import it without `export`"))))
(DFunDef false "ppResError" ((PCon "EffectLabelNoMembers" (PVar "n") (PVar "_m") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an effect label, not a type, and has no constructors; remove `(..)`"))))
(DFunDef false "ppResError" ((PCon "UnknownModule" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AsPatternMisplaced" PWild)) (ELit (LString "an `@` as-pattern is only allowed in a binding position: a lambda parameter, a do-block bind or a match pattern")))
(DFunDef false "ppResError" ((PCon "OrPatternMisplaced" PWild)) (ELit (LString "an or-pattern `(a | b)` is only allowed in a binding position: a lambda or function-clause parameter, a `let` left-hand side, a do-block bind or a match pattern")))
(DFunDef false "ppResError" ((PCon "OrPatternBinders" (PVar "xs") (PVar "ys") (PVar "steer") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the alternatives of an or-pattern must bind the same names, but one binds ")) (EApp (EVar "$core.display") (EApp (EVar "renderBinderSet") (EVar "xs")))) (ELit (LString " and another binds "))) (EApp (EVar "$core.display") (EApp (EVar "renderBinderSet") (EVar "ys")))) (ELit (LString ""))) (EIf (EVar "steer") (ELit (LString "; a match-arm guard uses `if`, not `|`")) (ELit (LString "")))))
(DFunDef false "ppResError" ((PCon "NonRecursiveValueLet" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is not in scope in its own binding; a line indented deeper than the `let` continues it, and a recursive function is `let rec "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...` with a lambda on the right"))))
(DFunDef false "ppResError" ((PCon "DuplicateBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "clauses of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` must be contiguous; group its clauses and signature together"))))
(DFunDef false "ppResError" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; rename or remove this one"))))
(DFunDef false "ppResError" ((PCon "ClauseArityMismatch" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the clauses of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` must take the same number of parameters, but the first takes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "a")))) (ELit (LString " and this one takes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "b")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "DuplicateSignature" (PVar "n") PWild (PCon "Some" (PCon "Loc" PWild (PVar "l") PWild PWild PWild)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, first defined at line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString "; rename or remove this one"))))
(DFunDef false "ppResError" ((PCon "DuplicateSignature" (PVar "n") PWild (PCon "None"))) (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, first defined earlier in this file; rename or remove this one"))))
(DFunDef false "ppResError" ((PCon "OrphanSignature" (PVar "n") PWild (PCon "Some" PWild))) (EBinOp "++" (EBinOp "++" (ELit (LString "type signature for `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no binding in this module"))))
(DFunDef false "ppResError" ((PCon "OrphanSignature" (PVar "n") PWild (PCon "None"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type signature for `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no binding in this module; define `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` or remove the signature"))))
(DFunDef false "ppResError" ((PCon "DefaultWithoutSignature" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "` gives `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` a default body but no signature; an interface declares the type of each member: add `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : <type>` above the default"))))
(DFunDef false "ppResError" ((PCon "DuplicateBinder" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound more than once in this "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "; rename one occurrence"))))
(DFunDef false "ppResError" ((PCon "AmbiguousOccurrence" (PVar "n") (PVar "mods") (PVar "decls") PWild)) (EMatch (EApp (EVar "dedup") (EVar "mods")) (arm (PList (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "mods"))))) (ELit (LString " declarations imported from `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which exports both; an alias of that import binds both, so "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "declRemedy") (ELit (LString "import it from the module that declares the one you mean instead"))) (EApp (EVar "localMember") (EVar "n"))) (EVar "decls")))) (ELit (LString "")))) (arm (PVar "distinct") ((GBool (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "distinct")) (EApp (EVar "listLen") (EVar "mods"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EBinOp "/=" (EFieldAccess (EVar "d") "adName") (EVar "n")))) (EVar "decls"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound to "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and to "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString "`"))))) (EVar "decls"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "declRemedy") (ELit (LString "import the one you mean under a name no other import binds"))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString " as <alias>"))))) (EVar "decls")))) (ELit (LString "")))) (arm (PVar "distinct") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is exported by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "distinct")))) (ELit (LString "; import it from one of them under an alias with `import <mod>.{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " as <alias>}`"))))))
(DFunDef false "ppResError" ((PCon "AmbiguousQualifiedOccurrence" (PVar "n") (PVar "imps") (PVar "decls") PWild)) (EBlock (DoLet false false (PVar "alias") (EApp (EVar "fst") (EApp (EVar "splitDotted") (EVar "n")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is bound through the alias `"))) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "` (importing "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "m")) (ELit (LString "`"))))) (EApp (EVar "dedup") (EVar "imps")))))) (ELit (LString ") to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "decls"))))) (ELit (LString " declarations, in "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "adModule"))) (EVar "decls"))))) (ELit (LString "; an alias does not separate the declarations it carries, so "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "declRemedy") (ELit (LString "import it under a member alias from the module that declares the one you mean"))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (ELit (LString " as <name>"))))) (EVar "decls")))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "AmbiguousPrivateOccurrence" (PVar "n") (PVar "subj") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is private to `"))) (EApp (EVar "$core.display") (EVar "subj"))) (ELit (LString "`, the subject of this test module, and is also exported by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; import it from only one of them, or under an alias with `import <mod>.{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " as <alias>}`"))))
(DFunDef false "ppResError" ((PCon "AmbiguousConstructor" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous constructor: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is brought into scope by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; qualify it with a module alias, `import <mod> as <alias>` then `<alias>."))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "AmbiguousType" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous type: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is brought into scope by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; qualify it with a module alias, `import <mod> as <alias>` then `<alias>."))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "UnboundAuthority" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown authority `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: an authority name must be bound to its left in the same signature, such as `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String) -> <FileRead "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ">`; bind it there or write the label bare"))))
(DFunDef false "ppResError" ((PCon "UnboundSuperVariable" (PVar "iface") (PVar "v") (PVar "params") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` in the `requires` clause of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` is not one of its type parameters; a superinterface takes the parameters of the interface that requires it (here "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))) (EVar "params"))))) (ELit (LString ")"))))
(DFunDef false "ppResError" ((PCon "UnboundHeadVariable" (PVar "keyword") (PVar "name") (PVar "params") (PVar "v") PWild)) (EBlock (DoLet false false (PVar "remedy") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "declare it on the head, `")) (EApp (EVar "$core.display") (EVar "keyword"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EBinOp "++" (EVar "params") (EListLit (EVar "v"))))))) (ELit (LString " = ...`")))) (EApp (EVar "lowerTypeHelp") (EVar "v")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` is not a parameter of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DFunDef false "ppResError" ((PCon "UnboundHeadRow" (PVar "keyword") (PVar "name") (PVar "params") (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect row variable `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` is not a parameter of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, so the row it ends would be read as closed; declare it on the head, `"))) (EApp (EVar "$core.display") (EVar "keyword"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "name") (EBinOp "++" (EVar "params") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " : Effect)"))))))))) (ELit (LString " = ...`, or write the row without it"))))
(DFunDef false "ppResError" ((PCon "UnboundRequireVariable" (PVar "req") (PVar "iface") (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "` of `requires "))) (EApp (EVar "$core.display") (EVar "req"))) (ELit (LString "` is not in the head of this `impl "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`; a `requires` clause can only name the head's type variables"))))
(DFunDef false "ppResError" ((PCon "MisplacedAuthorityBinder" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "a named argument `(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : ...)` can only be the argument of an arrow; move it to an arrow's argument position or drop the name"))))
(DFunDef false "ppResError" ((PCon "MisplacedContext" (PCon "InsideType") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "contextPhrase") (EVar "ifaces")))) (ELit (LString " is written inside a type, where it constrains nothing; a context goes at the start of a signature, before the whole type"))))
(DFunDef false "ppResError" ((PCon "MisplacedContext" (PCon "OnAlias") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "contextPhrase") (EVar "ifaces")))) (ELit (LString " is written in a type alias, which cannot carry one: a signature that names the alias would not have it; write the context on each signature that uses the alias"))))
(DFunDef false "ppResError" ((PCon "MisplacedContext" (PCon "OnField") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "contextPhrase") (EVar "ifaces")))) (ELit (LString " is written on a constructor's field, which cannot carry one; write it on the signatures of the functions that use the field"))))
(DFunDef false "ppResError" ((PCon "AmbiguousEffect" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous effect label: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is declared by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString ", and both are in scope; name the one you mean in one import"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "choices"))) (ELit (LString ","))))) (EApp (EApp (EVar "importChoices") (EVar "n")) (EVar "mods")))))) (ELit (LString " and in no other"))))
(DFunDef false "ppResError" ((PCon "AmbiguousInterface" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous interface: `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is brought into scope by "))) (EApp (EVar "$core.display") (EApp (EVar "ambigModPhrase") (EVar "mods")))) (ELit (LString "; qualify it with a module alias, `import <mod> as <alias>` then `<alias>."))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "`"))))
(DFunDef false "ppResError" ((PCon "InternalExternAccess" (PVar "n") (PVar "cls") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an internal-only primitive and cannot be used outside the standard library; "))) (EApp (EVar "$core.display") (EApp (EVar "internalRemedy") (EVar "cls")))) (ELit (LString ""))))
(DFunDef false "ppResError" ((PCon "InternalExternWrapped" (PVar "n") (PVar "mid") (PVar "member") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an internal-only primitive and cannot be used outside the standard library; the library's function for it is `"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`: add `import "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "}`"))))
(DFunDef false "ppResError" ((PCon "DuplicateInterfaceMethod" (PVar "m") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` is declared by two interfaces in this module, `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; rename it in one of them"))))
(DFunDef false "ppResError" ((PCon "DuplicateMethodValue" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "duplicate definition of `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: this module declares it as a method of interface `"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "` and as a top-level binding; rename one of them"))))
(DFunDef false "ppResError" ((PCon "ImportOwnName" (PVar "n") PWild (PVar "own"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is imported here and also declared in this module"))) (EApp (EVar "$core.display") (EApp (EVar "ownDeclText") (EVar "own")))) (ELit (LString "; rename one of them"))))
(DFunDef false "ppResError" ((PCon "DuplicateReexport" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is re-exported here from `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "` and also from `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`, and they are two declarations; re-export one of them"))))
(DFunDef false "ppResError" ((PCon "ReassignImmutable" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot reassign `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: bindings are immutable; shadow it with `let "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...`, or make it a `Ref` and write `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " := ...`"))))
(DFunDef false "ppResError" ((PCon "AssignUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is defined here to assign to; a definition inside a block starts with `let`, as in `let "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = ...`"))))
(DFunDef false "ppResError" ((PCon "ForeignCall" PWild PWild (PVar "message") PWild)) (EVar "message"))
(DTypeSig false "libraryError" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "libraryError" ((PCon "AbstractCtorUnbound" (PVar "n") (PVar "m") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EApp (EVar "dottedBare") (EVar "n")))) (ELit (LString "` is exported abstractly by `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, so "))) (EApp (EVar "$core.display") (EApp (EVar "throughModule") (EVar "m")))) (ELit (LString "")))))
(DFunDef false "libraryError" ((PCon "AbstractCtorImport" (PVar "n") (PVar "t") (PVar "m") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a constructor of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly, so "))) (EApp (EVar "$core.display") (EApp (EVar "throughModule") (EVar "m")))) (ELit (LString "")))))
(DFunDef false "libraryError" ((PCon "AbstractFieldUse" (PVar "n") (PVar "t") (PVar "m") PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a field of `"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` exports abstractly, so "))) (EApp (EVar "$core.display") (EApp (EVar "throughModule") (EVar "m")))) (ELit (LString "")))))
(DFunDef false "libraryError" ((PCon "NoExportedConstructors" (PVar "n") (PVar "m") PWild (PCon "Some" (PTuple PWild (PCon "DeclAbstractData"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` exports no constructors from module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, which exports it abstractly; remove `(..)`")))))
(DFunDef false "libraryError" (PWild) (EVar "None"))
(DTypeSig false "throughModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "throughModule" ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "a value of it is made and read by the functions of `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` alone"))))
(DTypeSig true "otherPlaces" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "otherPlaces" ((PCon "Repeated" (PVar "first") (PVar "others"))) (EApp (EApp (EVar "otherPlacesOf") (EVar "first")) (EVar "others")))
(DFunDef false "otherPlaces" (PWild) (ELit (LString "")))
(DTypeSig false "otherPlacesOf" (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "String"))))
(DFunDef false "otherPlacesOf" ((PVar "first") (PVar "repeats")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "resErrorName") (EVar "first"))) (DoLet false true (PVar "linesOf") (ELam ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "repeats") (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "resErrorName") (EVar "e")) (EVar "name"))))) (EApp (EMethodRef "filterMap") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "locLine")) (EVar "resErrorLoc")))) (EVar "unique")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "otherNames") (EVar "first")) (EVar "repeats"))) (DoLet false true (PVar "shown") (ELam ((PVar "n")) (EMatch (EApp (EVar "linesOf") (EApp (EVar "Some") (EVar "n"))) (arm (PCons (PVar "l") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` (line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString ")")))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))))) (DoLet false false (PVar "othersText") (EMatch (EVar "others") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "; the same import binds ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "someOf") (ELit (LInt 4))) (EVar "shown")) (EVar "others")))) (ELit (LString "")))))) (DoLet false false (PVar "again") (EMatch (ETuple (EApp (EVar "linesOf") (EVar "own")) (EApp (EApp (EMethodRef "map") (EVar "locLine")) (EApp (EVar "resErrorLoc") (EVar "first")))) (arm (PTuple (PList (PVar "line")) (PCon "Some" (PVar "at"))) ((GBool (EBinOp "==" (EVar "line") (EVar "at")))) (ELit (LString ", and again on this line"))) (arm (PTuple (PVar "lines") (PVar "at")) () (EApp (EVar "againOnLines") (EApp (EApp (EVar "filterList") (ELam ((PVar "l")) (EBinOp "/=" (EApp (EVar "Some") (EVar "l")) (EVar "at")))) (EVar "lines")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "again"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "othersText"))) (ELit (LString ""))))))
(DTypeSig true "againOnLines" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "againOnLines" ((PList)) (ELit (LString "")))
(DFunDef false "againOnLines" ((PList (PVar "l"))) (EBinOp "++" (EBinOp "++" (ELit (LString ", and again on line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString ""))))
(DFunDef false "againOnLines" ((PVar "ls")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and again on lines ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "someOf") (ELit (LInt 3))) (EVar "intToString")) (EVar "ls")))) (ELit (LString ""))))
(DTypeSig false "someOf" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "String")))))
(DFunDef false "someOf" ((PVar "n") (PVar "show") (PVar "items")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "listLen") (EVar "items")) (EVar "n"))) (DoLet false false (PVar "shown") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 1))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "show")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "items"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))))) (EApp (EApp (EMethodRef "map") (EVar "show")) (EVar "items")))) (DoExpr (EMatch (EApp (EVar "reverseL") (EVar "shown")) (arm (PCons (PVar "lastItem") (PAs "earlier" (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "reverseL") (EVar "earlier"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "lastItem"))) (ELit (LString "")))) (arm PWild () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "shown")))))))
(DTypeSig true "resErrorCode" (TyFun (TyCon "ResError") (TyCon "DiagCode")))
(DFunDef false "resErrorCode" ((PCon "UnboundVariable" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableExported" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableRenamed" PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableIsModule" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorCode") (EVar "e")))
(DFunDef false "resErrorCode" ((PCon "TypeAsValue" PWild (PVar "inPattern") PWild)) (EIf (EVar "inPattern") (EVar "RUnknownCtor") (EVar "RUnbound")))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableIsField" PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundVariableIsUnimportedModule" PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundQualifiedElsewhere" PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "UnboundQualifiedMember" PWild PWild PWild PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "TypeAsQualifier" PWild PWild (PVar "inPattern") PWild)) (EIf (EVar "inPattern") (EVar "RUnknownCtor") (EVar "RUnbound")))
(DFunDef false "resErrorCode" ((PCon "UnknownConstructor" PWild PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "UnknownType" PWild PWild PWild)) (EVar "RUnknownType"))
(DFunDef false "resErrorCode" ((PCon "UnknownTypeExported" PWild PWild PWild)) (EVar "RUnknownType"))
(DFunDef false "resErrorCode" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorCode") (EVar "e")))
(DFunDef false "resErrorCode" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorCode") (EVar "e")))
(DFunDef false "resErrorCode" ((PCon "InterfaceAsType" PWild PWild PWild)) (EVar "RUnknownType"))
(DFunDef false "resErrorCode" ((PCon "UnknownEffect" PWild PWild)) (EVar "RUnknownEffect"))
(DFunDef false "resErrorCode" ((PCon "UnknownField" PWild PWild PWild)) (EVar "RUnknownField"))
(DFunDef false "resErrorCode" ((PCon "FieldNotInRecord" PWild PWild PWild PWild)) (EVar "RFieldNotInRecord"))
(DFunDef false "resErrorCode" ((PCon "UpdateOfPositionalCtor" PWild PWild)) (EVar "RFieldNotInRecord"))
(DFunDef false "resErrorCode" ((PCon "PatternOfPositionalCtor" PWild PWild PWild)) (EVar "RUnknownField"))
(DFunDef false "resErrorCode" ((PCon "DuplicateDefinition" PWild PWild PWild)) (EVar "RDuplicateDef"))
(DFunDef false "resErrorCode" ((PCon "UnknownInterface" PWild PWild)) (EVar "RUnknownInterface"))
(DFunDef false "resErrorCode" ((PCon "TypeAsInterface" PWild PWild)) (EVar "RUnknownInterface"))
(DFunDef false "resErrorCode" ((PCon "MethodNotInInterface" PWild PWild PWild)) (EVar "RMethodNotInInterface"))
(DFunDef false "resErrorCode" ((PCon "ExternWithBody" PWild PWild)) (EVar "RExternWithBody"))
(DFunDef false "resErrorCode" ((PCon "PrivateNameAccess" PWild PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "PrivateNameElsewhere" PWild PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "UnexportedName" PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "PreludeNameImport" PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "PreludeNameMeant" PWild PWild PWild PWild)) (EVar "RPrivateName"))
(DFunDef false "resErrorCode" ((PCon "NoExportedConstructors" PWild PWild PWild PWild)) (EVar "RNoExportedCtors"))
(DFunDef false "resErrorCode" ((PCon "NewtypeCtorNotExported" PWild PWild PWild)) (EVar "RNewtypeCtorPrivate"))
(DFunDef false "resErrorCode" ((PCon "PrivilegedReexport" PWild PWild PWild)) (EVar "RPrivilegedReexport"))
(DFunDef false "resErrorCode" ((PCon "SettledConstructors" PWild PWild PWild PWild)) (EVar "RNoExportedCtors"))
(DFunDef false "resErrorCode" ((PCon "BareCtorImport" PWild PWild PWild PWild)) (EVar "RBareCtorImport"))
(DFunDef false "resErrorCode" ((PCon "AbstractCtorImport" PWild PWild PWild PWild)) (EVar "RAbstractCtorImport"))
(DFunDef false "resErrorCode" ((PCon "AbstractFieldUse" PWild PWild PWild PWild)) (EVar "RUnknownField"))
(DFunDef false "resErrorCode" ((PCon "TypeOnlyCtor" PWild PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "NewtypeCtorUnbound" PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "AbstractCtorUnbound" PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "CtorTypeNotImported" PWild PWild PWild)) (EVar "RUnknownCtor"))
(DFunDef false "resErrorCode" ((PCon "EffectLabelNoMembers" PWild PWild PWild)) (EVar "REffectLabelNoMembers"))
(DFunDef false "resErrorCode" ((PCon "UnknownModule" PWild PWild)) (EVar "RUnknownModule"))
(DFunDef false "resErrorCode" ((PCon "NonRecursiveValueLet" PWild PWild)) (EVar "RNonrecValueLet"))
(DFunDef false "resErrorCode" ((PCon "DuplicateBinding" PWild PWild)) (EVar "RDuplicateBinding"))
(DFunDef false "resErrorCode" ((PCon "DuplicateValueBinding" PWild PWild)) (EVar "RDupBinding"))
(DFunDef false "resErrorCode" ((PCon "ClauseArityMismatch" PWild PWild PWild PWild)) (EVar "RClauseArity"))
(DFunDef false "resErrorCode" ((PCon "DuplicateSignature" PWild PWild PWild)) (EVar "RDuplicateSignature"))
(DFunDef false "resErrorCode" ((PCon "OrphanSignature" PWild PWild PWild)) (EVar "ROrphanSignature"))
(DFunDef false "resErrorCode" ((PCon "DefaultWithoutSignature" PWild PWild PWild)) (EVar "RDefaultWithoutSignature"))
(DFunDef false "resErrorCode" ((PCon "DuplicateBinder" PWild PWild PWild)) (EVar "RDupBinder"))
(DFunDef false "resErrorCode" ((PCon "AsPatternMisplaced" PWild)) (EVar "RAsPatternMisplaced"))
(DFunDef false "resErrorCode" ((PCon "OrPatternMisplaced" PWild)) (EVar "ROrPatternMisplaced"))
(DFunDef false "resErrorCode" ((PCon "OrPatternBinders" PWild PWild PWild PWild)) (EVar "ROrPatternBinders"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousOccurrence" PWild PWild PWild PWild)) (EVar "RAmbiguousOccurrence"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousPrivateOccurrence" PWild PWild PWild PWild)) (EVar "RAmbiguousOccurrence"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousQualifiedOccurrence" PWild PWild PWild PWild)) (EVar "RAmbiguousOccurrence"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousConstructor" PWild PWild PWild)) (EVar "RAmbiguousCtor"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousType" PWild PWild PWild)) (EVar "RAmbiguousType"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousInterface" PWild PWild PWild)) (EVar "RAmbiguousInterface"))
(DFunDef false "resErrorCode" ((PCon "AmbiguousEffect" PWild PWild PWild)) (EVar "RAmbiguousEffect"))
(DFunDef false "resErrorCode" ((PCon "UnboundAuthority" PWild PWild)) (EVar "RUnboundAuthority"))
(DFunDef false "resErrorCode" ((PCon "UnboundSuperVariable" PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "UnboundHeadVariable" PWild PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "UnboundHeadRow" PWild PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "UnboundRequireVariable" PWild PWild PWild PWild)) (EVar "RUnboundTypeVar"))
(DFunDef false "resErrorCode" ((PCon "MisplacedAuthorityBinder" PWild PWild)) (EVar "RMisplacedAuthorityBinder"))
(DFunDef false "resErrorCode" ((PCon "MisplacedContext" PWild PWild PWild)) (EVar "RMisplacedContext"))
(DFunDef false "resErrorCode" ((PCon "InternalExternAccess" PWild PWild PWild)) (EVar "RInternalExtern"))
(DFunDef false "resErrorCode" ((PCon "InternalExternWrapped" PWild PWild PWild PWild)) (EVar "RInternalExtern"))
(DFunDef false "resErrorCode" ((PCon "ReassignImmutable" PWild PWild)) (EVar "RImmutableAssign"))
(DFunDef false "resErrorCode" ((PCon "AssignUnbound" PWild PWild)) (EVar "RUnbound"))
(DFunDef false "resErrorCode" ((PCon "ForeignCall" PWild (PVar "isUnbound") PWild PWild)) (EIf (EVar "isUnbound") (EVar "RUnbound") (EVar "TNotAFunction")))
(DFunDef false "resErrorCode" ((PCon "DuplicateInterfaceMethod" PWild PWild PWild PWild)) (EVar "RDuplicateIfaceMethod"))
(DFunDef false "resErrorCode" ((PCon "DuplicateMethodValue" PWild PWild PWild)) (EVar "RDuplicateMethodValue"))
(DFunDef false "resErrorCode" ((PCon "ImportOwnName" PWild PWild PWild)) (EVar "RImportOwnName"))
(DFunDef false "resErrorCode" ((PCon "DuplicateReexport" PWild PWild PWild PWild)) (EVar "RDuplicateReexport"))
(DTypeSig false "ambigModPhrase" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "ambigModPhrase" ((PCons (PVar "a") (PCons (PVar "b") (PList)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "both `")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`"))))
(DFunDef false "ambigModPhrase" ((PVar "mods")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "m")) (ELit (LString "`"))))) (EVar "mods"))))
(DTypeSig false "declRemedy" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "AmbigDecl")) (TyCon "String")))))
(DFunDef false "declRemedy" ((PVar "lead") (PVar "member") (PVar "decls")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EVar "member") (EFieldAccess (EVar "d") "adName")))) (ELit (LString "}`"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "adAlone"))) (EVar "decls")))) (DoLet false false (PVar "shared") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString "` declares a `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adName"))) (ELit (LString "` and also re-exports another, which no import of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "adModule"))) (ELit (LString "` separates"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EFieldAccess (EVar "d") "adAlone")))) (EVar "decls")))) (DoLet false false (PVar "named") (EMatch (EVar "imports") (arm (PList) () (ELit (LString "no import names one of them alone"))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " or "))) (EVar "imports")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EBinOp "::" (EVar "named") (EVar "shared"))))))
(DTypeSig false "localMember" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "localMember" ((PVar "n") (PVar "d")) (EIf (EBinOp "==" (EVar "d") (EVar "n")) (EVar "d") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))
(DTypeSig false "ownDeclText" (TyFun (TyApp (TyCon "Option") (TyCon "OwnDecl")) (TyCon "String")))
(DFunDef false "ownDeclText" ((PCon "None")) (ELit (LString "")))
(DFunDef false "ownDeclText" ((PCon "Some" (PCon "OwnValue" (PVar "l")))) (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "intToString") (EVar "l"))))
(DFunDef false "ownDeclText" ((PCon "Some" (PCon "OwnType" (PVar "l")))) (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "intToString") (EVar "l"))))
(DFunDef false "ownDeclText" ((PCon "Some" (PCon "OwnCtorOf" (PVar "t") (PVar "l")))) (EBlock (DoLet false false (PVar "decl") (EApp (EVar "backticked") (EBinOp "++" (ELit (LString "data ")) (EVar "t")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", by ")) (EApp (EVar "$core.display") (EVar "decl"))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "l")))) (ELit (LString ""))))))
