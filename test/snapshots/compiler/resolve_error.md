# META
source_lines=699
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_error.mdk - the errors the resolve stage reports, as
-- data: `ResError`, the name, place and suggestion each one carries, and the
-- s-expression dump the resolve fixtures pin.  Their text is
-- `frontend/resolve_error_text.mdk`.

import support.foreign_names.{interfaceAliases}
import frontend.ast.{Loc(..)}
import support.util.{escStr, joinWith, lookupAssoc}
import frontend.visibility.{TypeDeclKind(..)}
import frontend.resolve_trust.{TrustClass}

-- ── Errors ──────────────────────────────────────────────────────────────

-- One declaration an ambiguous occurrence may mean, as its remedy names it: the
-- declaring module, the declared name, and whether that module's own export
-- surface binds the name to this declaration alone.  It does not when the module
-- declares a method and re-exports another of that spelling (SHADOW-SEMANTICS
-- L10(a)), and then no import of that module names its own declaration.
public export data AmbigDecl = AmbigDecl {
  adModule : String,
  adName : String,
  adAlone : Bool,
}

-- What the location of an unknown-constructor error starts at.  A pattern with
-- no place of its own (`PLoc`) has its error on the construct around it (a
-- clause's body, a `match`'s scrutinee): text other than the constructor.
public export data CtorPlace = AtConstructor | AroundPattern

-- What `m.member` is to be written as, for a module `m`: a qualified name the module
-- answers, or a name in scope that the module does not hold.
public export data ModuleMember =
  | NoMember
  | QualifiedMember String
  | ScopedMember String

-- What is known of an error beside what it reports.
public export data ErrorContext =
  -- The declaration it points at is a library's, which a program does not edit.
  | InLibrary
  -- The name it reports stands before `.member`; and [member], when that is in scope
  -- from outside the file.
  | Receiver String (Option String)
  -- The suggestion it carries is a name the file itself binds.
  | NearOwnName
  -- How what was written is called, where another module holds it.
  | CalledElsewhere String
  -- A type and its constructor joined by `::`, which Medaka reads as a cons.
  | ColonPath

-- Stage B (WS-4 / F6): every ctor carries a trailing `Option Loc` — the source
-- span of the offending node, paired with the current location as tracked
-- during the walk.  Expression-position errors carry the enclosing `ELoc` span
-- threaded through the walk; decl/build-phase errors with no node in scope carry
-- `None` (rendered as the oracle's dummy {0,0} range / `<unknown location>`).
public export data ResError =
  -- trailing `Option String` = nearest in-scope name suggestion (edit-distance
  -- "did you mean"), None when no candidate is close enough (ERROR-QUALITY §4.1)
  | UnboundVariable String (Option Loc) (Option String)
  -- [Receiver] and [NearOwnName] tell `withStdlibExports` what resolve saw, and no
  -- error keeps them after it.
  | Within ErrorContext ResError
  -- The name of a type where a value is read, or in a pattern (the flag).
  | TypeAsValue String Bool (Option Loc)
  -- an unbound name that IS exported by a module the file already `import`s
  -- (bare or selective-but-missing-this-name), or by a stdlib module it does not
  -- import (`withStdlibExports`): name, exporting module ids (never empty).
  -- Takes priority over the generic edit-distance UnboundVariable suggestion
  -- (audit finding #5) — the fix is "select this name from the import", not a
  -- typo correction, and a fuzzy edit-distance match against an unrelated name
  -- is actively misleading here.
  | UnboundVariableExported String (List String) (Option Loc)
  -- an unbound name that the library has under another spelling
  -- (`libraryRenames`), which a module exports: the name written, the library's
  -- name, the exporting module ids (never empty).
  | UnboundVariableRenamed String String (List String) (Option Loc)
  -- an unbound name that is itself the id of a module this file `import`s: a
  -- module is no value, and a near name of the same case is unrelated.  The member
  -- is what was written after the name.
  | UnboundVariableIsModule String ModuleMember (Option Loc)
  -- the name is only a field's: the name, and a type that declares the field
  | UnboundVariableIsField String String (Option Loc)
  -- an unbound name that is the id of a library module this file does not
  -- import (`list.get` with no `import list`), with the modules that export a
  -- value of that name, offered after the module (`json.decoder` exports a
  -- decoder named `list`), and what was written after the name.
  | UnboundVariableIsUnimportedModule String (List String) ModuleMember (Option Loc)
  -- an alias-qualified reference (`Alias.name`) that fails to resolve, while the
  -- BARE suffix `name` resolves elsewhere in scope (the prelude, or another
  -- module) — the aliased module supplies an `impl` for that method but does
  -- not itself define or re-export it, and `Alias.name` only binds names the
  -- aliased module defines/re-exports itself (#1287). Fields: full qualified
  -- name, alias, bare member name.
  | UnboundQualifiedElsewhere String String String (Option Loc)
  -- an alias-qualified reference (`Alias.name`) to a name the aliased module
  -- does not export and nothing else in scope binds.  Fields: full qualified
  -- name, the aliased module's id, bare member name, and the nearest name the
  -- module does export, spelled with the alias.
  | UnboundQualifiedMember String String String (Option Loc) (Option String)
  -- `Option String` = suggested constructor name (`suggestCtor`): a curated
  -- alias (`Just`→`Some`, …; see `haskellCtorAliases`), else the nearest
  -- constructor in scope.  The `CtorPlace` says what the location is.
  -- `T.name` where [T] is a type and no module's qualifier, and [name] is in
  -- scope as it is; the flag marks a constructor in a pattern
  | TypeAsQualifier String String Bool (Option Loc)
  | UnknownConstructor String (Option Loc) (Option String) CtorPlace
  -- trailing `Option String` = nearest in-scope TYPE name suggestion (same
  -- did-you-mean policy as UnboundVariable, candidates drawn from env.types)
  | UnknownType String (Option Loc) (Option String)
  -- an unknown type that a module the file already `import`s exports: name,
  -- exporting module ids (never empty).  The remedy is to select it from the
  -- import, as `UnboundVariableExported` is for a value.
  | UnknownTypeExported String (List String) (Option Loc)
  -- an error for a name under a qualifier that no import binds (`List.reverse`,
  -- `Map.Map`), with the qualifier and the modules whose import would bind it
  -- (never empty).
  | UnboundQualifier String (List String) ResError
  -- an error that one mistake causes at several places (`foldRepeats`,
  -- `compiler/frontend/resolve_repeats.mdk`): the one reported, then those at the others,
  -- of the same name or of one that the same mistake leaves unbound
  | Repeated ResError (List ResError)
  -- a type position holding the name of an interface: the name as written and the
  -- interface, which differ where the name is another language's
  | InterfaceAsType String String (Option Loc)
  | UnknownEffect String (Option Loc)
  -- The field, with what to write instead.
  | UnknownField String (Option String) (Option Loc)
  -- The field, the constructor it is written on, and what to write instead.
  | FieldNotInRecord String String (Option String) (Option Loc)
  -- `C { e | f = v }` where the constructor `C` declares no named field
  | UpdateOfPositionalCtor String (Option Loc)
  -- a record pattern `C { a, b }` of a constructor whose arguments are positional
  | PatternOfPositionalCtor String (List String) (Option Loc)
  | DuplicateDefinition String String (Option Loc)
  | UnknownInterface String (Option Loc)
  -- a constraint whose head names a type in scope and no interface
  | TypeAsInterface String (Option Loc)
  | MethodNotInInterface String String (Option Loc)
  | ExternWithBody String (Option Loc)
  -- multi-module path (resolve_module): import validation against real exports
  | PrivateNameAccess String String (Option Loc) (Option String)
  -- A name the imported module does not export, and the modules that do.
  | PrivateNameElsewhere String String (List String) (Option Loc)
  -- name, owning module; trailing `Option String` = the nearest name that module
  -- does export (same did-you-mean policy as UnboundVariable)
  -- name, owning module: the module declares the name and does not export it
  | UnexportedName String String (Option Loc)
  -- name, imported module: the module does not export the name, and the
  -- prelude binds it in every module
  | PreludeNameImport String String (Option Loc)
  -- An import of another language's name for a value of the prelude: the name, the
  -- prelude's name for it, and the module.
  | PreludeNameMeant String String String (Option Loc)
  | NoExportedConstructors String String (Option Loc) (Option (String, TypeDeclKind))
  -- type, owning module; trailing option = the type's declaring module and
  -- the kind of declaration it has there (`typeDeclOf`), None when no surface
  -- of the declaring module is visible
  | NewtypeCtorNotExported String String (Option Loc)
  -- member name as written (the type name for `T(..)`, or the ctor name for a
  -- direct `Ctor` import member), owning module.  A `newtype`'s constructor is
  -- unconditionally module-private (no `public newtype` spelling exists), so
  -- unlike NoExportedConstructors there is no `public export` remedy (#1311).
  | SettledConstructors String String String (Option Loc)
  -- type, imported module, the type's declaring module: `T(..)` of a type whose
  -- every constructor the imported module hides behind an own one of its spelling.
  | BareCtorImport String String (Option (String, String)) (Option Loc)
  -- ctor name as written, owning type name, the imported module and the type's
  -- declaring one when the first does not export the type: a selective member list
  -- names a
  -- data constructor directly (`import m.{Red}`) rather than its type.
  -- Ruled a reject, not a warning (#3314) — the fix is `T(..)` to bring the
  -- type's constructors in as a set, or an aliased `Alias.Ctor` reference.
  | AbstractCtorImport String String String (Option Loc)
  -- A field, the type that has it, and the module that exports the type abstractly.
  | AbstractFieldUse String String String (Option Loc)
  -- ctor name as written, owning type, owning module: a selective member list
  -- names a constructor of a type the module exports abstractly
  -- (`export data`, no `public`).  The ctor exists but is withheld.
  | TypeOnlyCtor String String String (Option Loc)
  -- constructor, its type, the module an import names that type from: a
  -- constructor occurrence bound by no import because the type was imported by
  -- a plain member or a dotted name, which binds the type alone.  The remedy
  -- is the `(..)` form of that import.
  | NewtypeCtorUnbound String (Option Loc)
  -- ctor spelling: an expression occurrence of a `newtype`'s constructor, which
  -- no import form binds, where the spelling is the imported type's own.
  | AbstractCtorUnbound String String (Option Loc)
  -- ctor spelling, declaring module: the same occurrence of a constructor of
  -- a type its declaring module exports abstractly.
  | CtorTypeNotImported String (List (String, String)) (Option Loc)
  -- constructor, then (declaring module, type) for each type with that
  -- constructor in a module the file imports: a constructor occurrence that
  -- nothing binds because no import names its type.
  | PrivilegedReexport String String (Option Loc)
  -- name, subject module: a test sibling's `export import` of its subject
  -- names something the subject does not export, which the sibling sees only
  -- through its privilege (design §3.1 re-export row).
  | EffectLabelNoMembers String String (Option Loc)
  -- effect label name, owning module: `Label(..)` on an effect label — an
  -- effect label has no constructors or fields to bring, unlike a type, so
  -- `(..)` names nothing.  The bare `Label` import (no `(..)`) is unaffected.
  | UnknownModule String (Option Loc)
  -- `import` of a module not among known exports
  -- misplaced surface constructs that survive desugar
  | NonRecursiveValueLet String (Option Loc)
  -- `let x = … x …` (no `rec`) referencing itself
  | DuplicateBinding String (Option Loc)
  -- Phase 148: non-contiguous clauses of a top-level binding
  -- a nullary top-level VALUE binding (`x = e`, no params) defined >=2× — a
  -- genuine duplicate (a value binding admits exactly one clause), unlike a
  -- multi-clause function whose clauses each carry >=1 discriminating pattern
  | DuplicateValueBinding String (Option Loc)
  -- a clause group whose clauses take different numbers of parameters: the
  -- name, the group's first clause's count, the differing clause's count
  | ClauseArityMismatch String Int Int (Option Loc)
  -- S-2: a top-level name carries >=2 own type signatures (`f : T` written
  -- twice for the same `f`) — the unambiguous discriminator between a
  -- legitimate multi-clause function (exactly ONE signature, N clause bodies)
  -- and two unrelated definitions that happen to share a name (each with its
  -- OWN signature).  Second String = this occurrence's loc (for the
  -- diagnostic's own position); third = the EARLIER signature's loc (so the
  -- message can name where the first definition is).  A duplicate WITHOUT a
  -- repeated signature (both clauses unsignatured) is not an error: the clause
  -- the earlier ones cover gets `W-UNREACHABLE-CLAUSE`
  -- (`compiler/frontend/exhaust.mdk`).
  | DuplicateSignature String (Option Loc) (Option Loc)
  -- A default body of an interface member that the interface gives no
  -- signature (`helloI x = …` with no `helloI : …`).  Fields: the member, the
  -- interface, the member's name site.
  | DefaultWithoutSignature String String (Option Loc)
  -- A top-level type signature whose name no declaration in the same module
  -- binds (`total : List Int -> Int` beside `totl xs = …`).  Fields: the
  -- signature's name, the span of that name, and the nearest same-module
  -- binding that has no signature of its own, when one is close enough to be
  -- the other half of a misspelling.  That binding is the did-you-mean, whose
  -- fix renames the signature.
  | OrphanSignature String (Option Loc) (Option String)
  -- a variable bound more than once among binders introduced TOGETHER: a
  -- non-linear pattern (`(x, x)`, `Pair x x`) or a repeated parameter (`f x x`,
  -- `x x => …`).  The binder is non-linear → all but one occurrence is silently
  -- dropped (miscompiles).  First String = the noun phrase for the group
  -- ("pattern" / "parameter list"); second = the offending name.
  | DuplicateBinder String String (Option Loc)
  | AsPatternMisplaced (Option Loc)  -- `x@..` outside a binding LHS
  | OrPatternMisplaced (Option Loc)  -- `(a | b)` outside a binding LHS
  -- the alternatives of an or-pattern bind different names: the first
  -- alternative's names, the offending alternative's names, and whether an
  -- alternative is a bare identifier (the `pat | cond =>` guard habit).
  | OrPatternBinders (List String) (List String) Bool (Option Loc)
  -- name USED unqualified, exported by ≥2 non-`core` modules (use-time
  -- ambiguity; MAP-SET-AMBIGUITY-DESIGN.md): the importing module of each
  -- declaration, then the declarations
  | AmbiguousOccurrence String (List String) (List AmbigDecl) (Option Loc)
  -- the same, when the name is private to the importing test sibling's subject
  -- (the subject, then the other exporting modules)
  | AmbiguousPrivateOccurrence String String (List String) (Option Loc)
  -- an alias-qualified `A.n` whose alias surfaces bind `n` to two or more
  -- declarations (SHADOW-SEMANTICS L10): the modules the imports aliased `A`
  -- name, then the declarations
  | AmbiguousQualifiedOccurrence String (List String) (List AmbigDecl) (Option Loc)
  -- CONSTRUCTOR (in a pattern or an expression) that ≥2 explicitly-imported
  -- non-`core` modules bring into scope under the same name (#674).  The
  -- constructor peer of AmbiguousOccurrence: without it a cross-module duplicate
  -- public ctor was silently resolved by load/import order, and typecheck's
  -- last-loaded-wins vs the native mangler's first-import-wins DISAGREED — check
  -- accepted, run was right, the native build CRASHED.  Fired at the USE site, so
  -- importing both but never using the ctor stays legal.
  | AmbiguousConstructor String (List String) (Option Loc)
  -- A type name that two or more non-`core` imports bring into scope under one
  -- spelling, in a signature, an annotation, or the head of a record pattern or
  -- literal: `AmbiguousOccurrence` for types.  It is reported where the name is
  -- used, so importing both and never naming the type is accepted, and a module's
  -- own declaration settles the name.
  | AmbiguousType String (List String) (Option Loc)
  -- INTERFACE name (a `=>` predicate, a superinterface, an impl `requires`, or the
  -- interface an `impl` is of) that ≥2 non-`core` imports bring into scope under
  -- one spelling (#1110 Stage A-1).  Same trigger and same limits as
  -- AmbiguousType; separate because interfaces are a SEPARATE NAMESPACE (a file
  -- may declare both `data Foo` and `interface Foo a` and check clean), so the two
  -- ambiguity sets are computed from disjoint export lists and must never be keyed
  -- together.
  | AmbiguousInterface String (List String) (Option Loc)
  -- EFFECT LABEL written in a row that ≥2 non-`core` imports bring into scope
  -- from DIFFERENT declaring modules.  A label is identified by its declaring
  -- module, so two same-spelled declarations are two effects and a row cannot
  -- name either by spelling alone.  A diamond (one declaration re-exported
  -- along two paths) is one provenance and is not ambiguous; the module's own
  -- declaration settles the name.
  | AmbiguousEffect String (List String) (Option Loc)
  -- an authority name written in a row (`<FileRead p>`) or a qualifier
  -- (`String @p`) with no `(p : T)` binder to its left in the same signature.
  -- Authority names are lexically bound, never implicitly quantified: a typo
  -- would otherwise silently become "any authority".
  | UnboundAuthority String (Option Loc)
  -- a type variable of an interface's `requires` clause that is not one of the
  -- interface's parameters: interface, variable, parameters.  A dictionary of the
  -- interface has no type to build that superinterface's dictionary at.
  | UnboundSuperVariable String String (List String) (Option Loc)
  -- a type variable of a type declaration's right-hand side that its head does
  -- not declare: keyword, type, parameters, variable.  Only an `Authority` may be
  -- bound by a constructor (EFFECTS-SEMANTICS §4.1).
  | UnboundHeadVariable String String (List String) String (Option Loc)
  -- a row variable of a type declaration's right-hand side that its head does
  -- not declare: keyword, type, parameters, variable.  Left to stand it would be
  -- read as the empty row, and the declaration would look effect-polymorphic.
  | UnboundHeadRow String String (List String) String (Option Loc)
  -- a type variable of an impl's `requires` clause that its head does not
  -- mention: the required interface, the implemented one, the variable.  No use
  -- of the impl gives it a type.
  | UnboundRequireVariable String String String (Option Loc)
  -- a `(name : T)` binder somewhere other than an arrow's domain.
  | MisplacedAuthorityBinder String (Option Loc)
  -- a context (`C a =>`) written where no declaration reads it, with the
  -- interfaces it names.
  | MisplacedContext ContextPlace (List String) (Option Loc)
  -- an internal-only array-kernel extern (arrayGetUnsafe, …) referenced from a
  -- module that is neither in the standard library nor compiled with
  -- `--allow-internal` (see internalExterns / Env.internalGuard); the class says
  -- which remedy applies where the module stands
  | InternalExternAccess String TrustClass (Option Loc)
  -- An internal primitive a library module wraps under its own name: the
  -- primitive, the module id and the member (`u8ToInt`, `u8`, `toInt`).
  | InternalExternWrapped String String String (Option Loc)
  -- beta mutability model (P0-5): a bare reassignment `x = e` of an existing
  -- binding. Bindings are immutable; `=` (without `let`) is not a declaration.
  -- Carries the reassigned name + span. Mutation lives on `Ref`/`:=`.
  | ReassignImmutable String (Option Loc)
  -- The same line where no binding `x` is in scope: a definition that lacks its
  -- `let`.
  | AssignUnbound String (Option Loc)
  -- What another language writes that parses here as an application or a field
  -- read.  Fields: the name at fault, whether nothing binds it, the whole
  -- message, and the name's span.
  | ForeignCall String Bool String (Option Loc)
  -- Q1 (Stage B / Phase 4b): TWO interfaces declared in ONE module declare the
  -- same METHOD name.  Fields: the method name, the interface that declared it
  -- FIRST, the interface re-declaring it.  Rejected ON DECLARATION, not at an
  -- ambiguous occurrence — see ifaceMethodCollisions for the ruling and its
  -- deliberate narrowing of acceptance.  Location-less by construction:
  -- `DInterface` carries no `Loc` (declLoc sends it to `None`) and `IfaceMethod`
  -- has none either, so there is no span to point at and none is fabricated.
  | DuplicateInterfaceMethod String String String (Option Loc)
  -- An interface method and a top-level function, value or extern of one name
  -- declared in one module.  Fields: the name, the interface, the span of the
  -- later of the two declarations.
  | DuplicateMethodValue String String (Option Loc)
  -- An explicit import binding a name the module also declares at top level.
  -- Fields: the bound name, the span of the import member, and the module's
  -- own declaration of it when one has a span.  A wildcard import of the name
  -- is not an error: the module's own declaration answers.
  | ImportOwnName String (Option Loc) (Option OwnDecl)
  -- Two `export import` members that carry two declarations under one name.
  -- Fields: the name, the module each member reads it from, and the later member.
  | DuplicateReexport String String String (Option Loc)

-- Where a module declares a name: a function or value at the line of its
-- first signature or clause, a type at its `data` line, a constructor at the
-- line of the `data` declaration that owns it, named.
public export data OwnDecl =
  | OwnValue Int
  | OwnType Int
  | OwnCtorOf String Int
  deriving (Eq, Debug)

-- The did-you-mean pair (misspelled name, suggested name) for a resolve error,
-- or None.  Only an error that carries a suggestion qualifies.
-- Consumed by diagnostics.mdk (Stage 2) to build the structured help/fix
-- JSON fields — the fix span is the misspelled name's own loc-start + its length.
export
resErrorDidYouMean : ResError -> Option (String, String)
resErrorDidYouMean (Repeated e _) = resErrorDidYouMean e
resErrorDidYouMean (Within _ e) = resErrorDidYouMean e
resErrorDidYouMean (UnboundVariable n _ (Some sug)) = Some (n, sug)
resErrorDidYouMean (UnboundVariableRenamed n sug _ _) = Some (n, sug)
resErrorDidYouMean (UnboundQualifiedMember n _ _ _ (Some sug)) = Some (n, sug)
resErrorDidYouMean (PrivateNameAccess n _ _ (Some sug)) = Some (n, sug)
resErrorDidYouMean (UnknownConstructor n _ (Some sug) _) = Some (n, sug)
resErrorDidYouMean (UnknownType n _ (Some sug)) = Some (n, sug)
resErrorDidYouMean (OrphanSignature n _ (Some sug)) = Some (n, sug)
resErrorDidYouMean (UnknownInterface n _) =
  map (sug => (n, sug)) (lookupAssoc n interfaceAliases)
resErrorDidYouMean _ = None

-- The name an error of an unbound name reports.
export
resErrorName : ResError -> Option String
resErrorName (UnboundVariable n _ _) = Some n
resErrorName (UnboundVariableExported n _ _) = Some n
resErrorName (UnboundQualifier _ _ e) = resErrorName e
resErrorName (TypeAsQualifier q member _ _) = Some "\{q}.\{member}"
resErrorName (UnknownType n _ _) = Some n
resErrorName (UnknownTypeExported n _ _) = Some n
resErrorName (MethodNotInInterface m _ _) = Some m
resErrorName (Repeated e _) = resErrorName e
resErrorName (Within _ e) = resErrorName e
resErrorName (TypeAsValue n _ _) = Some n
-- lint-disable-next-line rule-walker-wildcard
resErrorName _ = None

-- The error at its first place, for one that names others.
export
mistakeOf : ResError -> ResError
mistakeOf (Repeated e _) = e
mistakeOf e = e

-- True when [e] is placed on the construct around the name it reports, not on
-- the name: an edit anchored at its location would overwrite other text.
export
resErrorAroundName : ResError -> Bool
resErrorAroundName (UnknownConstructor _ _ _ AroundPattern) = True
resErrorAroundName (Repeated e _) = resErrorAroundName e
resErrorAroundName (Within _ e) = resErrorAroundName e
resErrorAroundName _ = False

-- True for a PrivateNameAccess, the one did-you-mean error whose location can
-- be the whole import statement rather than the misspelled name.
export
resErrorIsPrivateName : ResError -> Bool
resErrorIsPrivateName (PrivateNameAccess _ _ _ _) = True
resErrorIsPrivateName (Within _ e) = resErrorIsPrivateName e
resErrorIsPrivateName _ = False

-- The source span carried by a ResError (Stage B): consumed by diagnostics.mdk
-- to position the Diag (was uniformly `None` pre-Stage-B).
export
resErrorLoc : ResError -> Option Loc
resErrorLoc (UnboundVariable _ l _) = l
resErrorLoc (Within _ e) = resErrorLoc e
resErrorLoc (TypeAsValue _ _ l) = l
resErrorLoc (UnboundVariableExported _ _ l) = l
resErrorLoc (UnboundVariableRenamed _ _ _ l) = l
resErrorLoc (UnboundVariableIsModule _ _ l) = l
resErrorLoc (UnboundVariableIsField _ _ l) = l
resErrorLoc (UnboundVariableIsUnimportedModule _ _ _ l) = l
resErrorLoc (UnboundQualifiedElsewhere _ _ _ l) = l
resErrorLoc (UnboundQualifiedMember _ _ _ l _) = l
resErrorLoc (TypeAsQualifier _ _ _ l) = l
resErrorLoc (UnknownConstructor _ l _ _) = l
resErrorLoc (UnknownType _ l _) = l
resErrorLoc (UnknownTypeExported _ _ l) = l
resErrorLoc (UnboundQualifier _ _ e) = resErrorLoc e
resErrorLoc (Repeated e _) = resErrorLoc e
resErrorLoc (InterfaceAsType _ _ l) = l
resErrorLoc (UnknownEffect _ l) = l
resErrorLoc (UnknownField _ _ l) = l
resErrorLoc (FieldNotInRecord _ _ _ l) = l
resErrorLoc (UpdateOfPositionalCtor _ l) = l
resErrorLoc (PatternOfPositionalCtor _ _ l) = l
resErrorLoc (DuplicateDefinition _ _ l) = l
resErrorLoc (UnknownInterface _ l) = l
resErrorLoc (TypeAsInterface _ l) = l
resErrorLoc (MethodNotInInterface _ _ l) = l
resErrorLoc (ExternWithBody _ l) = l
resErrorLoc (PrivateNameAccess _ _ l _) = l
resErrorLoc (PrivateNameElsewhere _ _ _ l) = l
resErrorLoc (UnexportedName _ _ l) = l
resErrorLoc (PreludeNameImport _ _ l) = l
resErrorLoc (PreludeNameMeant _ _ _ l) = l
resErrorLoc (NoExportedConstructors _ _ l _) = l
resErrorLoc (NewtypeCtorNotExported _ _ l) = l
resErrorLoc (PrivilegedReexport _ _ l) = l
resErrorLoc (SettledConstructors _ _ _ l) = l
resErrorLoc (BareCtorImport _ _ _ l) = l
resErrorLoc (AbstractCtorImport _ _ _ l) = l
resErrorLoc (AbstractFieldUse _ _ _ l) = l
resErrorLoc (TypeOnlyCtor _ _ _ l) = l
resErrorLoc (NewtypeCtorUnbound _ l) = l
resErrorLoc (AbstractCtorUnbound _ _ l) = l
resErrorLoc (CtorTypeNotImported _ _ l) = l
resErrorLoc (EffectLabelNoMembers _ _ l) = l
resErrorLoc (UnknownModule _ l) = l
resErrorLoc (NonRecursiveValueLet _ l) = l
resErrorLoc (DuplicateBinding _ l) = l
resErrorLoc (DuplicateValueBinding _ l) = l
resErrorLoc (ClauseArityMismatch _ _ _ l) = l
resErrorLoc (DuplicateSignature _ l _) = l
resErrorLoc (OrphanSignature _ l _) = l
resErrorLoc (DefaultWithoutSignature _ _ l) = l
resErrorLoc (DuplicateBinder _ _ l) = l
resErrorLoc (AsPatternMisplaced l) = l
resErrorLoc (OrPatternMisplaced l) = l
resErrorLoc (OrPatternBinders _ _ _ l) = l
resErrorLoc (AmbiguousOccurrence _ _ _ l) = l
resErrorLoc (AmbiguousPrivateOccurrence _ _ _ l) = l
resErrorLoc (AmbiguousQualifiedOccurrence _ _ _ l) = l
resErrorLoc (AmbiguousConstructor _ _ l) = l
resErrorLoc (AmbiguousType _ _ l) = l
resErrorLoc (AmbiguousInterface _ _ l) = l
resErrorLoc (AmbiguousEffect _ _ l) = l
resErrorLoc (UnboundAuthority _ l) = l
resErrorLoc (UnboundSuperVariable _ _ _ l) = l
resErrorLoc (UnboundHeadVariable _ _ _ _ l) = l
resErrorLoc (UnboundHeadRow _ _ _ _ l) = l
resErrorLoc (UnboundRequireVariable _ _ _ l) = l
resErrorLoc (MisplacedAuthorityBinder _ l) = l
resErrorLoc (MisplacedContext _ _ l) = l
resErrorLoc (InternalExternAccess _ _ l) = l
resErrorLoc (InternalExternWrapped _ _ _ l) = l
resErrorLoc (ReassignImmutable _ l) = l
resErrorLoc (AssignUnbound _ l) = l
resErrorLoc (ForeignCall _ _ _ l) = l
resErrorLoc (DuplicateInterfaceMethod _ _ _ l) = l
resErrorLoc (DuplicateMethodValue _ _ l) = l
resErrorLoc (ImportOwnName _ l _) = l
resErrorLoc (DuplicateReexport _ _ _ l) = l

-- ── check_type ────────────────────────────────────────────────────────────
-- Where a context was written that no declaration reads.
public export data ContextPlace = InsideType | OnAlias | OnField

contextPlaceWord : ContextPlace -> String
contextPlaceWord InsideType = "InsideType"
contextPlaceWord OnAlias = "OnAlias"
contextPlaceWord OnField = "OnField"

export
homeKey : (String, String) -> String
homeKey (m, t) = "\{m}.\{t}"

-- ── Serialization (matches dev/diagdump.ml's sexp_error) ─────────────────
-- The loc field (Stage B) is dropped here — the sexp form mirrors the OCaml
-- diagdump's location-stripped serialization.
export
resErrorSexp : ResError -> String
-- NOTE: the suggestion field is deliberately NOT serialized — the sexp feeds the
-- resolve_modules gate and must stay stable (the suggestion is cosmetic).
resErrorSexp (UnboundVariable n _ _) = "(UnboundVariable " ++ escStr n ++ ")"
resErrorSexp (Within _ e) = resErrorSexp e
resErrorSexp (TypeAsValue n _ _) = "(TypeAsValue \{escStr n})"
resErrorSexp (UnboundVariableExported n ms _) =
  "(UnboundVariableExported \{escStr n} \{joinWith " " (map escStr ms)})"
resErrorSexp (UnboundVariableRenamed n sug ms _) =
  "(UnboundVariableRenamed \{escStr n} \{escStr sug} \{joinWith " " (map escStr ms)})"
resErrorSexp (UnboundVariableIsModule n _ _) =
  "(UnboundVariableIsModule \{escStr n})"
resErrorSexp (UnboundVariableIsField n owner _) =
  "(UnboundVariableIsField \{escStr n} \{escStr owner})"
resErrorSexp (UnboundVariableIsUnimportedModule n ms _ _) =
  "(UnboundVariableIsUnimportedModule \{escStr n} \{joinWith " " (map escStr ms)})"
resErrorSexp (UnboundQualifiedElsewhere n a b _) =
  "(UnboundQualifiedElsewhere \{escStr n} \{escStr a} \{escStr b})"
resErrorSexp (UnboundQualifiedMember n m b _ _) =
  "(UnboundQualifiedMember \{escStr n} \{escStr m} \{escStr b})"
resErrorSexp (TypeAsQualifier q member _ _) =
  "(TypeAsQualifier \{escStr q} \{escStr member})"
resErrorSexp (UnknownConstructor n _ _ _) =
  "(UnknownConstructor " ++ escStr n ++ ")"
-- NOTE: the suggestion field is deliberately NOT serialized here either (mirrors
-- UnboundVariable above) — keeps the resolve_modules gate's sexp stable.
resErrorSexp (UnknownType n _ _) = "(UnknownType " ++ escStr n ++ ")"
resErrorSexp (UnknownTypeExported n ms _) =
  "(UnknownTypeExported \{escStr n} \{joinWith " " (map escStr ms)})"
resErrorSexp (UnboundQualifier _ _ e) = resErrorSexp e
resErrorSexp (Repeated e _) = resErrorSexp e
resErrorSexp (InterfaceAsType n _ _) = "(UnknownType " ++ escStr n ++ ")"
resErrorSexp (UnknownEffect n _) = "(UnknownEffect " ++ escStr n ++ ")"
resErrorSexp (UnknownField n _ _) = "(UnknownField " ++ escStr n ++ ")"
resErrorSexp (FieldNotInRecord f r _ _) =
  "(FieldNotInRecord \{escStr f} \{escStr r})"
resErrorSexp (UpdateOfPositionalCtor c _) =
  "(UpdateOfPositionalCtor \{escStr c})"
resErrorSexp (PatternOfPositionalCtor c fields _) =
  "(PatternOfPositionalCtor \{escStr c} \{joinWith " " (map escStr fields)})"
resErrorSexp (DuplicateDefinition k n _) =
  "(DuplicateDefinition \{escStr k} \{escStr n})"
resErrorSexp (InternalExternAccess n _ _) =
  "(InternalExternAccess " ++ escStr n ++ ")"
resErrorSexp (InternalExternWrapped n mid member _) =
  "(InternalExternWrapped \{escStr n} \{escStr mid} \{escStr member})"
resErrorSexp (UnknownInterface n _) = "(UnknownInterface " ++ escStr n ++ ")"
resErrorSexp (TypeAsInterface n _) = "(TypeAsInterface " ++ escStr n ++ ")"
resErrorSexp (MethodNotInInterface m i _) =
  "(MethodNotInInterface \{escStr m} \{escStr i})"
resErrorSexp (ExternWithBody n _) = "(ExternWithBody " ++ escStr n ++ ")"
resErrorSexp (PrivateNameAccess n m _ _) =
  "(PrivateNameAccess \{escStr n} \{escStr m})"
resErrorSexp (PrivateNameElsewhere n m ms _) =
  "(PrivateNameElsewhere \{escStr n} \{escStr m} \{joinWith " " (map escStr ms)})"
resErrorSexp (UnexportedName n m _) = "(UnexportedName \{escStr n} \{escStr m})"
resErrorSexp (PreludeNameMeant n _ m _) =
  "(PreludeNameMeant \{escStr n} \{escStr m})"
resErrorSexp (PreludeNameImport n m _) =
  "(PreludeNameImport \{escStr n} \{escStr m})"
resErrorSexp (NoExportedConstructors n m _ _) =
  "(NoExportedConstructors \{escStr n} \{escStr m})"
resErrorSexp (NewtypeCtorNotExported n m _) =
  "(NewtypeCtorNotExported \{escStr n} \{escStr m})"
resErrorSexp (PrivilegedReexport n m _) =
  "(PrivilegedReexport \{escStr n} \{escStr m})"
resErrorSexp (SettledConstructors n m d _) =
  "(SettledConstructors \{escStr n} \{escStr m} \{escStr d})"
resErrorSexp (BareCtorImport n t _ _) =
  "(BareCtorImport \{escStr n} \{escStr t})"
resErrorSexp (AbstractFieldUse n t m _) =
  "(AbstractFieldUse \{escStr n} \{escStr t} \{escStr m})"
resErrorSexp (AbstractCtorImport n t m _) =
  "(AbstractCtorImport \{escStr n} \{escStr t} \{escStr m})"
resErrorSexp (TypeOnlyCtor n t m _) =
  "(TypeOnlyCtor \{escStr n} \{escStr t} \{escStr m})"
resErrorSexp (NewtypeCtorUnbound n _) = "(NewtypeCtorUnbound \{escStr n})"
resErrorSexp (AbstractCtorUnbound n m _) =
  "(AbstractCtorUnbound \{escStr n} \{escStr m})"
resErrorSexp (CtorTypeNotImported n homes _) =
  "(CtorTypeNotImported \{escStr n} \{joinWith " " (map (home => escStr (homeKey home)) homes)})"
resErrorSexp (EffectLabelNoMembers n m _) =
  "(EffectLabelNoMembers \{escStr n} \{escStr m})"
resErrorSexp (UnknownModule n _) = "(UnknownModule " ++ escStr n ++ ")"
resErrorSexp (NonRecursiveValueLet n _) =
  "(NonRecursiveValueLet " ++ escStr n ++ ")"
resErrorSexp (DuplicateBinding n _) = "(DuplicateBinding " ++ escStr n ++ ")"
resErrorSexp (DuplicateValueBinding n _) =
  "(DuplicateValueBinding " ++ escStr n ++ ")"
resErrorSexp (ClauseArityMismatch n a b _) =
  "(ClauseArityMismatch \{escStr n} \{intToString a} \{intToString b})"
resErrorSexp (DuplicateSignature n _ _) =
  "(DuplicateSignature " ++ escStr n ++ ")"
resErrorSexp (OrphanSignature n _ _) = "(OrphanSignature " ++ escStr n ++ ")"
resErrorSexp (DefaultWithoutSignature n i _) =
  "(DefaultWithoutSignature \{escStr n} \{escStr i})"
resErrorSexp (DuplicateBinder k n _) =
  "(DuplicateBinder \{escStr k} \{escStr n})"
resErrorSexp (AsPatternMisplaced _) = "AsPatternMisplaced"
resErrorSexp (OrPatternMisplaced _) = "OrPatternMisplaced"
resErrorSexp (OrPatternBinders xs ys _ _) =
  "(OrPatternBinders \{joinWith " " (map escStr xs)} | \{joinWith " " (map escStr ys)})"
resErrorSexp (AmbiguousOccurrence n mods _ _) =
  "(AmbiguousOccurrence " ++ joinWith " " (escStr n :: map escStr mods) ++ ")"
resErrorSexp (AmbiguousQualifiedOccurrence n imps decls _) =
  "(AmbiguousQualifiedOccurrence "
    ++ joinWith
      " "
      (escStr n :: map escStr (imps ++ map (d => d.adModule) decls))
    ++ ")"
resErrorSexp (AmbiguousPrivateOccurrence n subj mods _) =
  "(AmbiguousPrivateOccurrence "
    ++ joinWith " " (escStr n :: escStr subj :: map escStr mods)
    ++ ")"
resErrorSexp (AmbiguousConstructor n mods _) =
  "(AmbiguousConstructor " ++ joinWith " " (escStr n :: map escStr mods) ++ ")"
resErrorSexp (AmbiguousType n mods _) =
  "(AmbiguousType " ++ joinWith " " (escStr n :: map escStr mods) ++ ")"
resErrorSexp (AmbiguousInterface n mods _) =
  "(AmbiguousInterface " ++ joinWith " " (escStr n :: map escStr mods) ++ ")"
resErrorSexp (AmbiguousEffect n mods _) =
  "(AmbiguousEffect " ++ joinWith " " (escStr n :: map escStr mods) ++ ")"
resErrorSexp (UnboundAuthority n _) = "(UnboundAuthority " ++ escStr n ++ ")"
resErrorSexp (UnboundSuperVariable iface v _ _) =
  "(UnboundSuperVariable \{escStr iface} \{escStr v})"
resErrorSexp (UnboundHeadVariable _ name _ v _) =
  "(UnboundHeadVariable \{escStr name} \{escStr v})"
resErrorSexp (UnboundHeadRow _ name _ v _) =
  "(UnboundHeadRow \{escStr name} \{escStr v})"
resErrorSexp (UnboundRequireVariable req _ v _) =
  "(UnboundRequireVariable \{escStr req} \{escStr v})"
resErrorSexp (MisplacedAuthorityBinder n _) =
  "(MisplacedAuthorityBinder " ++ escStr n ++ ")"
resErrorSexp (MisplacedContext place ifaces _) =
  "(MisplacedContext \{contextPlaceWord place} \{joinWith " " (map escStr ifaces)})"
resErrorSexp (ReassignImmutable n _) = "(ReassignImmutable " ++ escStr n ++ ")"
resErrorSexp (AssignUnbound n _) = "(AssignUnbound \{escStr n})"
resErrorSexp (ForeignCall n _ _ _) = "(ForeignCall \{escStr n})"
resErrorSexp (DuplicateInterfaceMethod m a b _) =
  "(DuplicateInterfaceMethod \{escStr m} \{escStr a} \{escStr b})"
resErrorSexp (DuplicateMethodValue n i _) =
  "(DuplicateMethodValue \{escStr n} \{escStr i})"
resErrorSexp (ImportOwnName n _ _) = "(ImportOwnName \{escStr n})"
resErrorSexp (DuplicateReexport n a b _) =
  "(DuplicateReexport \{escStr n} \{escStr a} \{escStr b})"

-- String key for an `Option Loc`, used only to distinguish dedup candidates
-- (NOT a serialization contract like resErrorSexp): `None` collapses to a
-- fixed marker (matching UnknownType's un-threaded decl-level errors, which all
-- carry `None`), a real `Loc` renders its span so two errors at DIFFERENT real
-- locations are never conflated.
export
locKey : Option Loc -> String
locKey None = "-"
locKey (Some (Loc f sl sc el ec)) =
  "\{f}:\{intToString sl}:\{intToString sc}:\{intToString el}:\{intToString ec}"

-- Attach a real Loc to a ResError that was constructed with `None` (some
-- privacy/abstract-ctor errors — e.g. from the bare `UseName` case in
-- importedNamesMM — carry no loc of their own, only the ModuleExports, not
-- the importing DUse's span). Errors from a UseGroup member (pubErrLoc /
-- expandMemberErrs) already carry that member's own `Some` loc — PRESERVE it
-- rather than clobbering with the whole-statement loc, so the diagnostic
-- squiggles just the offending name.
export
withResErrorLoc : Loc -> ResError -> ResError
withResErrorLoc loc (PrivateNameAccess n m None s) =
  PrivateNameAccess n m (Some loc) s
withResErrorLoc loc (Within c e) = Within c (withResErrorLoc loc e)
withResErrorLoc _ (PrivateNameAccess n m (Some l) s) =
  PrivateNameAccess n m (Some l) s
withResErrorLoc loc (UnexportedName n m None) = UnexportedName n m (Some loc)
withResErrorLoc loc (NoExportedConstructors n m None d) =
  NoExportedConstructors n m (Some loc) d
-- lint-disable-next-line rule-walker-wildcard
withResErrorLoc _ e = e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "foreign_names") ((mem "interfaceAliases" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "joinWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "TypeDeclKind" true))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" false))))
(DData Public "AmbigDecl" () ((variant "AmbigDecl" (ConNamed (field "adModule" (TyCon "String")) (field "adName" (TyCon "String")) (field "adAlone" (TyCon "Bool"))))) ())
(DData Public "CtorPlace" () ((variant "AtConstructor" (ConPos)) (variant "AroundPattern" (ConPos))) ())
(DData Public "ModuleMember" () ((variant "NoMember" (ConPos)) (variant "QualifiedMember" (ConPos (TyCon "String"))) (variant "ScopedMember" (ConPos (TyCon "String")))) ())
(DData Public "ErrorContext" () ((variant "InLibrary" (ConPos)) (variant "Receiver" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (variant "NearOwnName" (ConPos)) (variant "CalledElsewhere" (ConPos (TyCon "String"))) (variant "ColonPath" (ConPos))) ())
(DData Public "ResError" () ((variant "UnboundVariable" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "Within" (ConPos (TyCon "ErrorContext") (TyCon "ResError"))) (variant "TypeAsValue" (ConPos (TyCon "String") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableExported" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableRenamed" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableIsModule" (ConPos (TyCon "String") (TyCon "ModuleMember") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableIsField" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableIsUnimportedModule" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "ModuleMember") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundQualifiedElsewhere" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundQualifiedMember" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "TypeAsQualifier" (ConPos (TyCon "String") (TyCon "String") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownConstructor" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")) (TyCon "CtorPlace"))) (variant "UnknownType" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "UnknownTypeExported" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundQualifier" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "ResError"))) (variant "Repeated" (ConPos (TyCon "ResError") (TyApp (TyCon "List") (TyCon "ResError")))) (variant "InterfaceAsType" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownEffect" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownField" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "FieldNotInRecord" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UpdateOfPositionalCtor" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PatternOfPositionalCtor" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateDefinition" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownInterface" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TypeAsInterface" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MethodNotInInterface" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ExternWithBody" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PrivateNameAccess" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "PrivateNameElsewhere" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnexportedName" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PreludeNameImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PreludeNameMeant" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "NoExportedConstructors" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TypeDeclKind"))))) (variant "NewtypeCtorNotExported" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SettledConstructors" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "BareCtorImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AbstractCtorImport" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AbstractFieldUse" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TypeOnlyCtor" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "NewtypeCtorUnbound" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AbstractCtorUnbound" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "CtorTypeNotImported" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PrivilegedReexport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "EffectLabelNoMembers" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownModule" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "NonRecursiveValueLet" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateBinding" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateValueBinding" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ClauseArityMismatch" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateSignature" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DefaultWithoutSignature" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "OrphanSignature" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "DuplicateBinder" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AsPatternMisplaced" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "OrPatternMisplaced" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "OrPatternBinders" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousOccurrence" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "AmbigDecl")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousPrivateOccurrence" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousQualifiedOccurrence" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "AmbigDecl")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousConstructor" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousType" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousInterface" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousEffect" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundAuthority" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundSuperVariable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundHeadVariable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundHeadRow" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundRequireVariable" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MisplacedAuthorityBinder" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MisplacedContext" (ConPos (TyCon "ContextPlace") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "InternalExternAccess" (ConPos (TyCon "String") (TyCon "TrustClass") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "InternalExternWrapped" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ReassignImmutable" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AssignUnbound" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ForeignCall" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateInterfaceMethod" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateMethodValue" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ImportOwnName" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "OwnDecl")))) (variant "DuplicateReexport" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "OwnDecl" () ((variant "OwnValue" (ConPos (TyCon "Int"))) (variant "OwnType" (ConPos (TyCon "Int"))) (variant "OwnCtorOf" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "OwnDecl")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnValue" (PVar "$der$a0")) (PCon "OwnValue" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnType" (PVar "$der$a0")) (PCon "OwnType" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnCtorOf" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OwnCtorOf" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OwnDecl")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnValue" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnType" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnCtorOf" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OwnCtorOf ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "resErrorDidYouMean" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "resErrorDidYouMean" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorDidYouMean") (EVar "e")))
(DFunDef false "resErrorDidYouMean" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorDidYouMean") (EVar "e")))
(DFunDef false "resErrorDidYouMean" ((PCon "UnboundVariable" (PVar "n") PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnboundVariableRenamed" (PVar "n") (PVar "sug") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnboundQualifiedMember" (PVar "n") PWild PWild PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "PrivateNameAccess" (PVar "n") PWild PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnknownConstructor" (PVar "n") PWild (PCon "Some" (PVar "sug")) PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnknownType" (PVar "n") PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "OrphanSignature" (PVar "n") PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnknownInterface" (PVar "n") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "sug")) (ETuple (EVar "n") (EVar "sug")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "interfaceAliases"))))
(DFunDef false "resErrorDidYouMean" (PWild) (EVar "None"))
(DTypeSig true "resErrorName" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "resErrorName" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "UnboundVariableExported" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorName") (EVar "e")))
(DFunDef false "resErrorName" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") PWild PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))))
(DFunDef false "resErrorName" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "UnknownTypeExported" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "MethodNotInInterface" (PVar "m") PWild PWild)) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "resErrorName" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorName") (EVar "e")))
(DFunDef false "resErrorName" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorName") (EVar "e")))
(DFunDef false "resErrorName" ((PCon "TypeAsValue" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" (PWild) (EVar "None"))
(DTypeSig true "mistakeOf" (TyFun (TyCon "ResError") (TyCon "ResError")))
(DFunDef false "mistakeOf" ((PCon "Repeated" (PVar "e") PWild)) (EVar "e"))
(DFunDef false "mistakeOf" ((PVar "e")) (EVar "e"))
(DTypeSig true "resErrorAroundName" (TyFun (TyCon "ResError") (TyCon "Bool")))
(DFunDef false "resErrorAroundName" ((PCon "UnknownConstructor" PWild PWild PWild (PCon "AroundPattern"))) (EVar "True"))
(DFunDef false "resErrorAroundName" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorAroundName") (EVar "e")))
(DFunDef false "resErrorAroundName" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorAroundName") (EVar "e")))
(DFunDef false "resErrorAroundName" (PWild) (EVar "False"))
(DTypeSig true "resErrorIsPrivateName" (TyFun (TyCon "ResError") (TyCon "Bool")))
(DFunDef false "resErrorIsPrivateName" ((PCon "PrivateNameAccess" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "resErrorIsPrivateName" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorIsPrivateName") (EVar "e")))
(DFunDef false "resErrorIsPrivateName" (PWild) (EVar "False"))
(DTypeSig true "resErrorLoc" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariable" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e")))
(DFunDef false "resErrorLoc" ((PCon "TypeAsValue" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableExported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableRenamed" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableIsModule" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableIsField" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableIsUnimportedModule" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundQualifiedElsewhere" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundQualifiedMember" PWild PWild PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "TypeAsQualifier" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownConstructor" PWild (PVar "l") PWild PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownType" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownTypeExported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e")))
(DFunDef false "resErrorLoc" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorLoc") (EVar "e")))
(DFunDef false "resErrorLoc" ((PCon "InterfaceAsType" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownEffect" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownField" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "FieldNotInRecord" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UpdateOfPositionalCtor" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PatternOfPositionalCtor" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateDefinition" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownInterface" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "TypeAsInterface" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "MethodNotInInterface" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ExternWithBody" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PrivateNameAccess" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PrivateNameElsewhere" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnexportedName" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PreludeNameImport" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PreludeNameMeant" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NoExportedConstructors" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NewtypeCtorNotExported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PrivilegedReexport" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "SettledConstructors" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "BareCtorImport" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AbstractCtorImport" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AbstractFieldUse" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "TypeOnlyCtor" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NewtypeCtorUnbound" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AbstractCtorUnbound" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "CtorTypeNotImported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "EffectLabelNoMembers" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownModule" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NonRecursiveValueLet" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateBinding" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateValueBinding" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ClauseArityMismatch" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateSignature" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "OrphanSignature" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DefaultWithoutSignature" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateBinder" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AsPatternMisplaced" (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "OrPatternMisplaced" (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "OrPatternBinders" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousOccurrence" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousPrivateOccurrence" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousQualifiedOccurrence" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousConstructor" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousType" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousInterface" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousEffect" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundAuthority" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundSuperVariable" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundHeadVariable" PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundHeadRow" PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundRequireVariable" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "MisplacedAuthorityBinder" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "MisplacedContext" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "InternalExternAccess" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "InternalExternWrapped" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ReassignImmutable" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AssignUnbound" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ForeignCall" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateInterfaceMethod" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateMethodValue" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ImportOwnName" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateReexport" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DData Public "ContextPlace" () ((variant "InsideType" (ConPos)) (variant "OnAlias" (ConPos)) (variant "OnField" (ConPos))) ())
(DTypeSig false "contextPlaceWord" (TyFun (TyCon "ContextPlace") (TyCon "String")))
(DFunDef false "contextPlaceWord" ((PCon "InsideType")) (ELit (LString "InsideType")))
(DFunDef false "contextPlaceWord" ((PCon "OnAlias")) (ELit (LString "OnAlias")))
(DFunDef false "contextPlaceWord" ((PCon "OnField")) (ELit (LString "OnField")))
(DTypeSig true "homeKey" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "homeKey" ((PTuple (PVar "m") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))
(DTypeSig true "resErrorSexp" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariable ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorSexp") (EVar "e")))
(DFunDef false "resErrorSexp" ((PCon "TypeAsValue" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeAsValue ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableExported" (PVar "n") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableExported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableRenamed" (PVar "n") (PVar "sug") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableRenamed ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sug")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableIsModule" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableIsModule ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableIsField" (PVar "n") (PVar "owner") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableIsField ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "owner")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") (PVar "ms") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableIsUnimportedModule ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundQualifiedElsewhere" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundQualifiedElsewhere ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundQualifiedMember" (PVar "n") (PVar "m") (PVar "b") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundQualifiedMember ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeAsQualifier ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "q")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "member")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownConstructor" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownConstructor ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownType ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownTypeExported" (PVar "n") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownTypeExported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorSexp") (EVar "e")))
(DFunDef false "resErrorSexp" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorSexp") (EVar "e")))
(DFunDef false "resErrorSexp" ((PCon "InterfaceAsType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownType ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownEffect" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownEffect ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownField" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownField ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "FieldNotInRecord" (PVar "f") (PVar "r") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(FieldNotInRecord ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "r")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UpdateOfPositionalCtor" (PVar "c") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UpdateOfPositionalCtor ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "c")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PatternOfPositionalCtor" (PVar "c") (PVar "fields") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PatternOfPositionalCtor ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "c")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "fields"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateDefinition" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateDefinition ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "InternalExternAccess" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(InternalExternAccess ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "InternalExternWrapped" (PVar "n") (PVar "mid") (PVar "member") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(InternalExternWrapped ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "mid")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "member")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownInterface ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "TypeAsInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeAsInterface ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "MethodNotInInterface" (PVar "m") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(MethodNotInInterface ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "i")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ExternWithBody" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ExternWithBody ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PrivateNameAccess" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PrivateNameAccess ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PrivateNameElsewhere" (PVar "n") (PVar "m") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PrivateNameElsewhere ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnexportedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnexportedName ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PreludeNameMeant" (PVar "n") PWild (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PreludeNameMeant ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PreludeNameImport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PreludeNameImport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NoExportedConstructors" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(NoExportedConstructors ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NewtypeCtorNotExported" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(NewtypeCtorNotExported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PrivilegedReexport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PrivilegedReexport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "SettledConstructors" (PVar "n") (PVar "m") (PVar "d") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(SettledConstructors ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "BareCtorImport" (PVar "n") (PVar "t") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(BareCtorImport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AbstractFieldUse" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(AbstractFieldUse ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AbstractCtorImport" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(AbstractCtorImport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "TypeOnlyCtor" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeOnlyCtor ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NewtypeCtorUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(NewtypeCtorUnbound ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AbstractCtorUnbound" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(AbstractCtorUnbound ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "CtorTypeNotImported" (PVar "n") (PVar "homes") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(CtorTypeNotImported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "home")) (EApp (EVar "escStr") (EApp (EVar "homeKey") (EVar "home"))))) (EVar "homes"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "EffectLabelNoMembers" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(EffectLabelNoMembers ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownModule" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownModule ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NonRecursiveValueLet" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(NonRecursiveValueLet ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateBinding ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateValueBinding ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ClauseArityMismatch" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(ClauseArityMismatch ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateSignature" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateSignature ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "OrphanSignature" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(OrphanSignature ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DefaultWithoutSignature" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DefaultWithoutSignature ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "i")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateBinder" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateBinder ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AsPatternMisplaced" PWild)) (ELit (LString "AsPatternMisplaced")))
(DFunDef false "resErrorSexp" ((PCon "OrPatternMisplaced" PWild)) (ELit (LString "OrPatternMisplaced")))
(DFunDef false "resErrorSexp" ((PCon "OrPatternBinders" (PVar "xs") (PVar "ys") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(OrPatternBinders ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "xs"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "ys"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousOccurrence" (PVar "n") (PVar "mods") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousOccurrence ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousQualifiedOccurrence" (PVar "n") (PVar "imps") (PVar "decls") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousQualifiedOccurrence ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EVar "map") (EVar "escStr")) (EBinOp "++" (EVar "imps") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "adModule"))) (EVar "decls"))))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousPrivateOccurrence" (PVar "n") (PVar "subj") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousPrivateOccurrence ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EBinOp "::" (EApp (EVar "escStr") (EVar "subj")) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "mods")))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousConstructor" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousConstructor ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousType" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousType ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousInterface" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousInterface ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousEffect" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousEffect ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundAuthority" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundAuthority ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundSuperVariable" (PVar "iface") (PVar "v") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundSuperVariable ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "iface")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundHeadVariable" PWild (PVar "name") PWild (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundHeadVariable ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "name")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundHeadRow" PWild (PVar "name") PWild (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundHeadRow ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "name")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundRequireVariable" (PVar "req") PWild (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundRequireVariable ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "req")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "MisplacedAuthorityBinder" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(MisplacedAuthorityBinder ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "MisplacedContext" (PVar "place") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(MisplacedContext ")) (EApp (EVar "$core.display") (EApp (EVar "contextPlaceWord") (EVar "place")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "escStr")) (EVar "ifaces"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ReassignImmutable" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ReassignImmutable ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AssignUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AssignUnbound ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ForeignCall" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ForeignCall ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateInterfaceMethod" (PVar "m") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateInterfaceMethod ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateMethodValue" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateMethodValue ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "i")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ImportOwnName" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ImportOwnName ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateReexport" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateReexport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DTypeSig true "locKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locKey" ((PCon "None")) (ELit (LString "-")))
(DFunDef false "locKey" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig true "withResErrorLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PCon "None") (PVar "s"))) (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "loc"))) (EVar "s")))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "Within" (PVar "c") (PVar "e"))) (EApp (EApp (EVar "Within") (EVar "c")) (EApp (EApp (EVar "withResErrorLoc") (EVar "loc")) (EVar "e"))))
(DFunDef false "withResErrorLoc" (PWild (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PCon "Some" (PVar "l")) (PVar "s"))) (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "l"))) (EVar "s")))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "UnexportedName" (PVar "n") (PVar "m") (PCon "None"))) (EApp (EApp (EApp (EVar "UnexportedName") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "loc"))))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "NoExportedConstructors" (PVar "n") (PVar "m") (PCon "None") (PVar "d"))) (EApp (EApp (EApp (EApp (EVar "NoExportedConstructors") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "loc"))) (EVar "d")))
(DFunDef false "withResErrorLoc" (PWild (PVar "e")) (EVar "e"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "foreign_names") ((mem "interfaceAliases" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "joinWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "TypeDeclKind" true))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" false))))
(DData Public "AmbigDecl" () ((variant "AmbigDecl" (ConNamed (field "adModule" (TyCon "String")) (field "adName" (TyCon "String")) (field "adAlone" (TyCon "Bool"))))) ())
(DData Public "CtorPlace" () ((variant "AtConstructor" (ConPos)) (variant "AroundPattern" (ConPos))) ())
(DData Public "ModuleMember" () ((variant "NoMember" (ConPos)) (variant "QualifiedMember" (ConPos (TyCon "String"))) (variant "ScopedMember" (ConPos (TyCon "String")))) ())
(DData Public "ErrorContext" () ((variant "InLibrary" (ConPos)) (variant "Receiver" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (variant "NearOwnName" (ConPos)) (variant "CalledElsewhere" (ConPos (TyCon "String"))) (variant "ColonPath" (ConPos))) ())
(DData Public "ResError" () ((variant "UnboundVariable" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "Within" (ConPos (TyCon "ErrorContext") (TyCon "ResError"))) (variant "TypeAsValue" (ConPos (TyCon "String") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableExported" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableRenamed" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableIsModule" (ConPos (TyCon "String") (TyCon "ModuleMember") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableIsField" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundVariableIsUnimportedModule" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "ModuleMember") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundQualifiedElsewhere" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundQualifiedMember" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "TypeAsQualifier" (ConPos (TyCon "String") (TyCon "String") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownConstructor" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")) (TyCon "CtorPlace"))) (variant "UnknownType" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "UnknownTypeExported" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundQualifier" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "ResError"))) (variant "Repeated" (ConPos (TyCon "ResError") (TyApp (TyCon "List") (TyCon "ResError")))) (variant "InterfaceAsType" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownEffect" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownField" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "FieldNotInRecord" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UpdateOfPositionalCtor" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PatternOfPositionalCtor" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateDefinition" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownInterface" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TypeAsInterface" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MethodNotInInterface" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ExternWithBody" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PrivateNameAccess" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "PrivateNameElsewhere" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnexportedName" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PreludeNameImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PreludeNameMeant" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "NoExportedConstructors" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TypeDeclKind"))))) (variant "NewtypeCtorNotExported" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "SettledConstructors" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "BareCtorImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AbstractCtorImport" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AbstractFieldUse" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TypeOnlyCtor" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "NewtypeCtorUnbound" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AbstractCtorUnbound" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "CtorTypeNotImported" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "PrivilegedReexport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "EffectLabelNoMembers" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnknownModule" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "NonRecursiveValueLet" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateBinding" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateValueBinding" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ClauseArityMismatch" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateSignature" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DefaultWithoutSignature" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "OrphanSignature" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "DuplicateBinder" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AsPatternMisplaced" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "OrPatternMisplaced" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "OrPatternBinders" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousOccurrence" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "AmbigDecl")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousPrivateOccurrence" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousQualifiedOccurrence" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "AmbigDecl")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousConstructor" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousType" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousInterface" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AmbiguousEffect" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundAuthority" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundSuperVariable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundHeadVariable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundHeadRow" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "UnboundRequireVariable" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MisplacedAuthorityBinder" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "MisplacedContext" (ConPos (TyCon "ContextPlace") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "InternalExternAccess" (ConPos (TyCon "String") (TyCon "TrustClass") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "InternalExternWrapped" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ReassignImmutable" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "AssignUnbound" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ForeignCall" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateInterfaceMethod" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DuplicateMethodValue" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "ImportOwnName" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "OwnDecl")))) (variant "DuplicateReexport" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "OwnDecl" () ((variant "OwnValue" (ConPos (TyCon "Int"))) (variant "OwnType" (ConPos (TyCon "Int"))) (variant "OwnCtorOf" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "OwnDecl")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnValue" (PVar "$der$a0")) (PCon "OwnValue" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnType" (PVar "$der$a0")) (PCon "OwnType" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnCtorOf" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OwnCtorOf" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OwnDecl")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnValue" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnType" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnCtorOf" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OwnCtorOf ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "resErrorDidYouMean" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "resErrorDidYouMean" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorDidYouMean") (EVar "e")))
(DFunDef false "resErrorDidYouMean" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorDidYouMean") (EVar "e")))
(DFunDef false "resErrorDidYouMean" ((PCon "UnboundVariable" (PVar "n") PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnboundVariableRenamed" (PVar "n") (PVar "sug") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnboundQualifiedMember" (PVar "n") PWild PWild PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "PrivateNameAccess" (PVar "n") PWild PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnknownConstructor" (PVar "n") PWild (PCon "Some" (PVar "sug")) PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnknownType" (PVar "n") PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "OrphanSignature" (PVar "n") PWild (PCon "Some" (PVar "sug")))) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "sug"))))
(DFunDef false "resErrorDidYouMean" ((PCon "UnknownInterface" (PVar "n") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "sug")) (ETuple (EVar "n") (EVar "sug")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "interfaceAliases"))))
(DFunDef false "resErrorDidYouMean" (PWild) (EVar "None"))
(DTypeSig true "resErrorName" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "resErrorName" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "UnboundVariableExported" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorName") (EVar "e")))
(DFunDef false "resErrorName" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") PWild PWild)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))))
(DFunDef false "resErrorName" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "UnknownTypeExported" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" ((PCon "MethodNotInInterface" (PVar "m") PWild PWild)) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "resErrorName" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorName") (EVar "e")))
(DFunDef false "resErrorName" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorName") (EVar "e")))
(DFunDef false "resErrorName" ((PCon "TypeAsValue" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "resErrorName" (PWild) (EVar "None"))
(DTypeSig true "mistakeOf" (TyFun (TyCon "ResError") (TyCon "ResError")))
(DFunDef false "mistakeOf" ((PCon "Repeated" (PVar "e") PWild)) (EVar "e"))
(DFunDef false "mistakeOf" ((PVar "e")) (EVar "e"))
(DTypeSig true "resErrorAroundName" (TyFun (TyCon "ResError") (TyCon "Bool")))
(DFunDef false "resErrorAroundName" ((PCon "UnknownConstructor" PWild PWild PWild (PCon "AroundPattern"))) (EVar "True"))
(DFunDef false "resErrorAroundName" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorAroundName") (EVar "e")))
(DFunDef false "resErrorAroundName" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorAroundName") (EVar "e")))
(DFunDef false "resErrorAroundName" (PWild) (EVar "False"))
(DTypeSig true "resErrorIsPrivateName" (TyFun (TyCon "ResError") (TyCon "Bool")))
(DFunDef false "resErrorIsPrivateName" ((PCon "PrivateNameAccess" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "resErrorIsPrivateName" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorIsPrivateName") (EVar "e")))
(DFunDef false "resErrorIsPrivateName" (PWild) (EVar "False"))
(DTypeSig true "resErrorLoc" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariable" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e")))
(DFunDef false "resErrorLoc" ((PCon "TypeAsValue" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableExported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableRenamed" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableIsModule" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableIsField" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundVariableIsUnimportedModule" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundQualifiedElsewhere" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundQualifiedMember" PWild PWild PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "TypeAsQualifier" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownConstructor" PWild (PVar "l") PWild PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownType" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownTypeExported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e")))
(DFunDef false "resErrorLoc" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorLoc") (EVar "e")))
(DFunDef false "resErrorLoc" ((PCon "InterfaceAsType" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownEffect" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownField" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "FieldNotInRecord" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UpdateOfPositionalCtor" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PatternOfPositionalCtor" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateDefinition" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownInterface" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "TypeAsInterface" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "MethodNotInInterface" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ExternWithBody" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PrivateNameAccess" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PrivateNameElsewhere" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnexportedName" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PreludeNameImport" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PreludeNameMeant" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NoExportedConstructors" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NewtypeCtorNotExported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "PrivilegedReexport" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "SettledConstructors" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "BareCtorImport" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AbstractCtorImport" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AbstractFieldUse" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "TypeOnlyCtor" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NewtypeCtorUnbound" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AbstractCtorUnbound" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "CtorTypeNotImported" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "EffectLabelNoMembers" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnknownModule" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "NonRecursiveValueLet" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateBinding" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateValueBinding" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ClauseArityMismatch" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateSignature" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "OrphanSignature" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DefaultWithoutSignature" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateBinder" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AsPatternMisplaced" (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "OrPatternMisplaced" (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "OrPatternBinders" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousOccurrence" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousPrivateOccurrence" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousQualifiedOccurrence" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousConstructor" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousType" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousInterface" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AmbiguousEffect" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundAuthority" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundSuperVariable" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundHeadVariable" PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundHeadRow" PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "UnboundRequireVariable" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "MisplacedAuthorityBinder" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "MisplacedContext" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "InternalExternAccess" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "InternalExternWrapped" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ReassignImmutable" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "AssignUnbound" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ForeignCall" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateInterfaceMethod" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateMethodValue" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "ImportOwnName" PWild (PVar "l") PWild)) (EVar "l"))
(DFunDef false "resErrorLoc" ((PCon "DuplicateReexport" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DData Public "ContextPlace" () ((variant "InsideType" (ConPos)) (variant "OnAlias" (ConPos)) (variant "OnField" (ConPos))) ())
(DTypeSig false "contextPlaceWord" (TyFun (TyCon "ContextPlace") (TyCon "String")))
(DFunDef false "contextPlaceWord" ((PCon "InsideType")) (ELit (LString "InsideType")))
(DFunDef false "contextPlaceWord" ((PCon "OnAlias")) (ELit (LString "OnAlias")))
(DFunDef false "contextPlaceWord" ((PCon "OnField")) (ELit (LString "OnField")))
(DTypeSig true "homeKey" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "homeKey" ((PTuple (PVar "m") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))
(DTypeSig true "resErrorSexp" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariable ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "Within" PWild (PVar "e"))) (EApp (EVar "resErrorSexp") (EVar "e")))
(DFunDef false "resErrorSexp" ((PCon "TypeAsValue" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeAsValue ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableExported" (PVar "n") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableExported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableRenamed" (PVar "n") (PVar "sug") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableRenamed ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "sug")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableIsModule" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableIsModule ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableIsField" (PVar "n") (PVar "owner") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableIsField ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "owner")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundVariableIsUnimportedModule" (PVar "n") (PVar "ms") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundVariableIsUnimportedModule ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundQualifiedElsewhere" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundQualifiedElsewhere ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundQualifiedMember" (PVar "n") (PVar "m") (PVar "b") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundQualifiedMember ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeAsQualifier ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "q")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "member")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownConstructor" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownConstructor ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownType ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownTypeExported" (PVar "n") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownTypeExported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "resErrorSexp") (EVar "e")))
(DFunDef false "resErrorSexp" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "resErrorSexp") (EVar "e")))
(DFunDef false "resErrorSexp" ((PCon "InterfaceAsType" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownType ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownEffect" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownEffect ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownField" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownField ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "FieldNotInRecord" (PVar "f") (PVar "r") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(FieldNotInRecord ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "r")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UpdateOfPositionalCtor" (PVar "c") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UpdateOfPositionalCtor ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "c")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PatternOfPositionalCtor" (PVar "c") (PVar "fields") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PatternOfPositionalCtor ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "c")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "fields"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateDefinition" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateDefinition ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "InternalExternAccess" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(InternalExternAccess ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "InternalExternWrapped" (PVar "n") (PVar "mid") (PVar "member") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(InternalExternWrapped ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "mid")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "member")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownInterface ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "TypeAsInterface" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeAsInterface ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "MethodNotInInterface" (PVar "m") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(MethodNotInInterface ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "i")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ExternWithBody" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ExternWithBody ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PrivateNameAccess" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PrivateNameAccess ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PrivateNameElsewhere" (PVar "n") (PVar "m") (PVar "ms") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PrivateNameElsewhere ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "ms"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnexportedName" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnexportedName ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PreludeNameMeant" (PVar "n") PWild (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PreludeNameMeant ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PreludeNameImport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PreludeNameImport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NoExportedConstructors" (PVar "n") (PVar "m") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(NoExportedConstructors ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NewtypeCtorNotExported" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(NewtypeCtorNotExported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "PrivilegedReexport" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(PrivilegedReexport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "SettledConstructors" (PVar "n") (PVar "m") (PVar "d") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(SettledConstructors ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "BareCtorImport" (PVar "n") (PVar "t") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(BareCtorImport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AbstractFieldUse" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(AbstractFieldUse ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AbstractCtorImport" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(AbstractCtorImport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "TypeOnlyCtor" (PVar "n") (PVar "t") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(TypeOnlyCtor ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NewtypeCtorUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(NewtypeCtorUnbound ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AbstractCtorUnbound" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(AbstractCtorUnbound ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "CtorTypeNotImported" (PVar "n") (PVar "homes") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(CtorTypeNotImported ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "home")) (EApp (EVar "escStr") (EApp (EVar "homeKey") (EVar "home"))))) (EVar "homes"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "EffectLabelNoMembers" (PVar "n") (PVar "m") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(EffectLabelNoMembers ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnknownModule" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnknownModule ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "NonRecursiveValueLet" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(NonRecursiveValueLet ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateBinding ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateValueBinding ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ClauseArityMismatch" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(ClauseArityMismatch ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateSignature" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateSignature ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "OrphanSignature" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(OrphanSignature ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DefaultWithoutSignature" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DefaultWithoutSignature ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "i")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateBinder" (PVar "k") (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateBinder ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AsPatternMisplaced" PWild)) (ELit (LString "AsPatternMisplaced")))
(DFunDef false "resErrorSexp" ((PCon "OrPatternMisplaced" PWild)) (ELit (LString "OrPatternMisplaced")))
(DFunDef false "resErrorSexp" ((PCon "OrPatternBinders" (PVar "xs") (PVar "ys") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(OrPatternBinders ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "xs"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "ys"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousOccurrence" (PVar "n") (PVar "mods") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousOccurrence ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousQualifiedOccurrence" (PVar "n") (PVar "imps") (PVar "decls") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousQualifiedOccurrence ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EBinOp "++" (EVar "imps") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "adModule"))) (EVar "decls"))))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousPrivateOccurrence" (PVar "n") (PVar "subj") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousPrivateOccurrence ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EBinOp "::" (EApp (EVar "escStr") (EVar "subj")) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "mods")))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousConstructor" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousConstructor ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousType" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousType ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousInterface" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousInterface ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AmbiguousEffect" (PVar "n") (PVar "mods") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AmbiguousEffect ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "escStr") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "mods"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundAuthority" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundAuthority ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundSuperVariable" (PVar "iface") (PVar "v") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundSuperVariable ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "iface")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundHeadVariable" PWild (PVar "name") PWild (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundHeadVariable ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "name")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundHeadRow" PWild (PVar "name") PWild (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundHeadRow ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "name")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "UnboundRequireVariable" (PVar "req") PWild (PVar "v") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(UnboundRequireVariable ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "req")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "v")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "MisplacedAuthorityBinder" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(MisplacedAuthorityBinder ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "MisplacedContext" (PVar "place") (PVar "ifaces") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(MisplacedContext ")) (EApp (EVar "$core.display") (EApp (EVar "contextPlaceWord") (EVar "place")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "escStr")) (EVar "ifaces"))))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ReassignImmutable" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ReassignImmutable ")) (EApp (EVar "escStr") (EVar "n"))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "AssignUnbound" (PVar "n") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(AssignUnbound ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ForeignCall" (PVar "n") PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ForeignCall ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateInterfaceMethod" (PVar "m") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateInterfaceMethod ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "m")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateMethodValue" (PVar "n") (PVar "i") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateMethodValue ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "i")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "ImportOwnName" (PVar "n") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(ImportOwnName ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString ")"))))
(DFunDef false "resErrorSexp" ((PCon "DuplicateReexport" (PVar "n") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(DuplicateReexport ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "b")))) (ELit (LString ")"))))
(DTypeSig true "locKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locKey" ((PCon "None")) (ELit (LString "-")))
(DFunDef false "locKey" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig true "withResErrorLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PCon "None") (PVar "s"))) (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "loc"))) (EVar "s")))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "Within" (PVar "c") (PVar "e"))) (EApp (EApp (EVar "Within") (EVar "c")) (EApp (EApp (EVar "withResErrorLoc") (EVar "loc")) (EVar "e"))))
(DFunDef false "withResErrorLoc" (PWild (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PCon "Some" (PVar "l")) (PVar "s"))) (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "l"))) (EVar "s")))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "UnexportedName" (PVar "n") (PVar "m") (PCon "None"))) (EApp (EApp (EApp (EVar "UnexportedName") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "loc"))))
(DFunDef false "withResErrorLoc" ((PVar "loc") (PCon "NoExportedConstructors" (PVar "n") (PVar "m") (PCon "None") (PVar "d"))) (EApp (EApp (EApp (EApp (EVar "NoExportedConstructors") (EVar "n")) (EVar "m")) (EApp (EVar "Some") (EVar "loc"))) (EVar "d")))
(DFunDef false "withResErrorLoc" (PWild (PVar "e")) (EVar "e"))
