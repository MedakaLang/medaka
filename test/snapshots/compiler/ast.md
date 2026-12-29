# META
source_lines=3407
stages=DESUGAR,MARK
# SOURCE
-- Medaka AST — the surface (pre-desugar) nodes,
-- the target the parser builds.  Post-parse-only nodes (EMethodRef,
-- EDictApp, EHeadAnnot) are intentionally omitted — the parser never produces
-- them.
--
-- Coverage grows with the parser.  This is the core node set; more expr,
-- pat, ty, and decl variants are added per slice.

import string.{join}

public export data Lit =
  | LInt Int
  | LFloat Float
  -- A `U64` constant, as its high and low 32-bit halves (each `0 .. 2^32 - 1`):
  -- the compiler's own `Int` is 63-bit, so it cannot hold the value itself.  The
  -- typechecker mints it for an integer literal whose type grounded to `U64`
  -- (`rewriteBinopExpr`), so in an expression it reaches only the interpreters
  -- and the emitters.  As a pattern it exists only when a wide literal is
  -- written in a binding (`exprToPat`), and the typechecker refuses it there
  -- (`inferU64LitPat`), so no engine ever matches against one.
  | LU64 Int Int
  -- An `I64` constant, as the high and low 32-bit halves of its 64-bit two's
  -- complement pattern, minted exactly where `LU64` is for a literal whose type
  -- grounded to `I64`.  It is a pattern nowhere: a literal pattern on an `I64` is
  -- refused as one on a `U64` is.
  | LI64 Int Int
  | LString String
  | LChar String
  -- A byte literal `b'a'`: a `U8` constant, 0-255.  Typed `U8` directly (never via
  -- `Num`), and replaced by the integer word before an engine sees it.
  | LByte Int
  | LBool Bool
  | LUnit
  deriving (Eq)

-- A source-location span for an expression (`loc`):
-- file, 1-based start line, 0-based start col, 1-based end line, 0-based end col.
-- Carried by the transparent `ELoc` wrapper the parser puts on atom/leaf and
-- statement-form expressions.  The `file` is filled by the caller (B.10.2b) —
-- the parser leaves it "".  Transparent to all semantics: every stage either
-- recurses through `ELoc` or strips it, so structural dumps are byte-identical
-- to the un-wrapped tree.  The one thing it changes is where a runtime error
-- reports itself: the Core IR lowering copies the span of an arithmetic
-- operand, a `match` or a refutable `let` onto that node's trap site, and the
-- native and WasmGC emitters print it.
public export data Loc = Loc String Int Int Int Int deriving (Eq)

-- The line a location starts on, counted from 1.
export
locLine : Loc -> Int
locLine (Loc _ line _ _ _) = line

-- The site a synthesized `DFunDef`, `DoLet` or `ELet` carries: the zero-width
-- 1:0 span the unlocated `parse` path gives every token, which the evaluator's
-- trap-site tracking reads as "no location".
export
noDeclLoc : Loc
noDeclLoc = Loc "" 1 0 1 0

-- The site of a body that stands in a module's heads for one they replaced or
-- left out (`frontend.decl_heads`): line 0, which no parser gives, so no source
-- body sits under it.
export
declHeadSite : Loc
declHeadSite = Loc "<declaration head>" 0 0 0 0

-- The constructor name and its payload position count (positional or named fields).
export
variantArity : Variant -> (String, Int)
variantArity (Variant n (ConPos tys)) = (n, length tys)
variantArity (Variant n (ConNamed fs _)) = (n, length fs)

-- ── Type-constructor identity ──────────────────────────────────────────────
-- WHERE a type-constructor head was declared.  `DICT-SEMANTICS.md` §8 I4 says
-- a declaration's identity is `(originModule, name)` and that a bare `String`
-- name is not a key; this is the `originModule` half, carried on the AST node
-- so resolve can stamp it ONCE instead of every downstream table re-deriving
-- it from a spelling (#1069, #1070, #1090, #1092, #1208, #1209).
--
-- THREE inhabitants, and the split is forced by spec, not taste:
--
--   * `OriginUnresolved` — the identity has not been ACQUIRED YET.  This is a
--     PIPELINE-STAGE marker, not an identity and not a wildcard: it is what a
--     parser-built node carries before resolve runs.  §8 I6.3 forbids an
--     `Option`-shaped origin precisely because `None` would have to mean
--     "absent" at every cross-module predicate, decided per call site; this
--     constructor instead means "not stamped yet", and NO predicate may
--     compare two of them equal or treat one as matching anything.  Draining
--     it — so that after resolve every head carries `OriginModule` or
--     `OriginBuiltin` — is the job of the LATER A-1 PRs.  It is deliberately
--     greppable, as is its sole producer `tyConUnresolved` below.
--   * `OriginBuiltin` — the reserved origin of a head the LANGUAGE provides
--     rather than a module: the tuple constructors (`TyCon "__tupleN__"`) and
--     any other builtin.  §8 I6.2 (a): `(Int, Int)` written in two modules is
--     ONE type, so a builtin head's origin is NOT the module it is written
--     in.  A mechanical "stamp every head with the module under elaboration"
--     breaks that conjunct silently, which is why the case is named here at
--     design time rather than discovered at the first tuple-instance failure.
--   * `OriginModule mid` — declared by that module.  §8 I6.3: the module id
--     is NON-EMPTY; `""` is not an identity and must never become one.
--
-- ⚠️ A rigid type VARIABLE deliberately has no inhabitant here.  §8's I6.1 ∧
-- I6.3 corollary says a fabricated head must not be carried by the
-- type-CONSTRUCTOR node at all — "carries no identity" has to be a structural
-- fact about the node.  The surface AST already satisfies that: `TyVar` is a
-- separate constructor.  The `Mono` level (`types/typecheck.mdk`) has since
-- reached the same shape: #1110 PR "A" split `TRigid` out of `TCon`, and unit D
-- gave `TCon` — and only `TCon` — a `TyConOrigin` field.
--
-- ⚠️ NOT an encoded/qualified string, and never renderable.  The printer
-- projects a type through `tyConSurface` straight back into the user's source
-- (`tools/printer.mdk`), and an alias-qualified name in TYPE position is a
-- parse error — so a qualified spelling stored here would make `medaka fmt` a
-- source-destroying operation.  Same class as the `__tupleN__` round-trip
-- `tyConSurface`'s own comment records.  Every renderer therefore STRIPS this
-- field exactly the way `ELoc` is stripped.
--
-- ── ALSO the DECLARATION-layer carrier (#1110) ──────────────────────────────
-- The same three inhabitants carry the identity of a type DECLARATION
-- (`DData`/`DNewtype`/`DTypeAlias`/`DInterface`, below), not just of an
-- occurrence.  ONE type rather than a parallel `DeclOrigin` on purpose: the two
-- layers name the same fact — §8 I4's `(originModule, name)` — and a second ADT
-- would need a conversion at every seam that relates a declaration to a head
-- spelling it, which is precisely the seam the arc exists to make trivial.
--
-- ⚠️ `OriginBuiltin` is NOT PRODUCED at the declaration layer, and that is a
-- fact about the language rather than about this pass: a builtin head is
-- builtin BECAUSE no module declares it, so there is no decl node to stamp.
-- The inhabitant is reachable in the type and unreachable in the data; do not
-- add a decl-layer producer for it, and do not read its absence as "cannot
-- happen" at a consumer that also sees occurrence origins.
--
-- ── ALSO the INTERFACE-OCCURRENCE carrier (#1110 PR B) ───────────────────────
-- `Constraint` / `Require` / `Super` / `DImpl` (below) each name an interface at
-- a USE site, and they reuse this same type for the same reason the declaration
-- layer does: `DInterface.ifaceOrigin` — the declaration these occurrences must
-- eventually be compared AGAINST — is already a `TyConOrigin`, so a parallel
-- `IfaceOrigin` would buy a conversion at exactly the seam (occurrence ↔ decl)
-- that the comparison lives on.  `OriginBuiltin` is unreachable for an interface
-- for the very same reason it is unreachable at the decl layer — an interface is
-- always declared by some module (`Eq`/`Ord`/`Debug` by `stdlib/core.mdk`, i.e.
-- `OriginModule "core"`) — so this widening adds no new dead inhabitant beyond
-- the one the paragraph above already documents and accepts.
public export data TyConOrigin =
  | OriginUnresolved
  | OriginBuiltin
  | OriginModule String

-- ── the INTERFACE IDENTITY KEY (#1047, Stage A-2 unit A-2.9) ─────────────────
-- §8 I4's `(originModule, name)` for an INTERFACE, rendered as ONE comparable
-- string so the downstream registries (Core IR's `CImplDefault`, eval's default
-- entries) can carry it in a plain `String` field rather than dragging
-- `TyConOrigin` into `ir/`, `backend/` and `eval/`.  `::` cannot occur in a
-- Medaka identifier, so `"b::Speak"` can never collide with a bare name — the
-- same discipline as typecheck's `<iface>@<slot>` key.
--
-- 🚨 `""` IS ABSENCE OF AN IDENTITY, NOT AN IDENTITY.  Resolve is explicit that
-- no predicate may treat two `OriginUnresolved` origins as matching each other
-- (`fillDeclOrigin`), and this function is the seam where that rule has to be
-- enforced for every consumer at once — hence `ifaceIdMatches` right below it,
-- which is the ONLY comparison any consumer may use.  `OriginBuiltin` is
-- unreachable for an interface (the language provides none; `Eq`/`Ord`/`Debug`
-- are declarations in `stdlib/core.mdk`), and it maps to absence for the same
-- reason: there is no module to name.
export
ifaceIdentity : TyConOrigin -> String -> String
ifaceIdentity (OriginModule m) name = "\{m}::\{name}"
ifaceIdentity OriginUnresolved _ = ""
ifaceIdentity OriginBuiltin _ = ""

-- The declared name in an `ifaceIdentity` string; a string that is no identity is
-- its own name, the list constructor's spelling `::` included.
export
identityName : String -> String
identityName key = match stringLastIndexOf "::" key
  Some at if at > 0 => stringSlice (at + 2) (stringLength key) key
  _ => key

-- The ONLY legal comparison on two `ifaceIdentity` strings: absence never
-- matches, not even itself.  A bare `==` would make two unstamped interfaces
-- compare EQUAL, which is exactly the cross-module confusion the carrier exists
-- to prevent (and which the flat/loader-less drivers would hit immediately,
-- since they deliberately stamp nothing — only `stampGraphTyOrigins` stamps).
--
-- ⚠️ `sameTyConHead` BELOW IS THE OPPOSITE RULE ON THE SAME ABSENCE, and the
-- two are meant to be read together: this one answers a LOOKUP (a miss is
-- loud, a false hit is silent), that one answers ACCEPTANCE (a false reject
-- refuses a valid program).  Neither shape may be copied to the other site;
-- the derivation is written at `sameTyConHead`.
export
ifaceIdMatches : String -> String -> Bool
ifaceIdMatches a b = a /= "" && a == b

-- The dictionary name an interface default body's RECEIVER evidence renders to: a
-- sibling or superclass call inside `method`'s default routes `RDict`/`RDictFwd` (or
-- a projection of it) to it.  It is a real parameter of the default's body (each
-- inheriting instance's entry in `core_ir_lower.lowerInheritedDefault`, eval's
-- `sharedDefaultValue`), bound to the dictionary of whichever instance the call
-- selected, so the body is inferred once and selects nothing.  `$` keeps it out of every user namespace.
export
defaultReceiverDict : String -> String
defaultReceiverDict method = "$self_\{method}"

-- ── Cross-cutting identity substrate ─────────────────────────
-- `Ns` + `Ident` generalize `TyConOrigin` from "which module declared this
-- TYPE head" to "which module declared this declaration, IN WHICH
-- NAMESPACE" — the substrate the Stage A-2 table-conversion units (each its
-- own PR) re-key their `universe*`/method/record/kind tables onto.  The
-- `Registry`/`MultiRegistry`/`SetRegistry` combinators built on top of
-- `Ident` live in `compiler/types/registry.mdk`: they need
-- `support/ordmap.mdk`, a dependency this file has no other reason to gain.
-- `Ns`/`IdentOrigin`/`Ident` are plain data with no such dependency, so they
-- sit beside the `TyConOrigin` they are derived from.
--
-- ── Gate cost of that split — MEASURED 2026-08-03 ──────────────────────────
-- ⚠️ DERIVE, do not trust these three numbers.  One command per path:
--   PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE=<file naming ONE path> sh test/preflight.sh
-- As measured on this tree: `compiler/frontend/ast.mdk` selects **16** gates;
-- `compiler/types/registry.mdk` selects **25** — the byte-identical set that
-- `compiler/types/typecheck.mdk` selects, so the new module costs a later
-- A-2 unit NOTHING (each such unit edits `typecheck.mdk` anyway).
-- `compiler/support/util.mdk` selects **103** (`test/preflight.sh`'s
-- mark_full blast-radius arm), which is the actual reason the combinators
-- are not in `compiler/support/`.
-- 🚨 An earlier draft of this comment called `ast.mdk` a "~26-gate import
-- surface" and `types/registry.mdk` "narrower".  Both numbers were invented
-- and the COMPARISON WAS INVERTED — `ast.mdk` is the narrower of the two
-- (16 < 25).  The split is therefore justified by the `support/` figure
-- above and by the dependency direction, NOT by ast-vs-registry gate counts.
--
-- SEVEN namespaces: the six declaration kinds #1070 catalogs as distinct
-- collision surfaces (a type name, an interface name, an interface method
-- name, a data/newtype constructor name, a record field name, and an ordinary
-- top-level value name) and an effect label, seven independent
-- spellings-may-collide domains.  MEASURED 2026-08-03, exit 0:
-- `data Cfg = MkCfg { size : Int }`
-- plus `interface Sizeable a where size : a -> Int` in one file checks
-- clean — `size` names two different declarations, in the FIELD and METHOD
-- namespaces, without colliding as declarations.  ONE `Ns`-tagged `Ident`
-- type rather than seven parallel identity types is deliberate: it means one
-- comparator (`deriving (Eq, Ord, Debug)` below — ONE derivation, not seven),
-- one collision-free key renderer (`identKey`, `types/registry.mdk`), and
-- one place a namespace tag can be forgotten.
--
-- The module scope (`frontend/name_scope.mdk`) already pays for this at
-- 2-namespace scale: the TYPE and IFACE namespaces keep their rows apart
-- because one file may declare both `data Foo = Foo` and
-- `interface Foo a where …` and check clean, so the two populations must
-- never meet on one key.
-- In `test/references_fixtures/iface_ty_collide/`, the type and the
-- interface share a spelling. The module scope holds their import rows
-- in separate namespace tables, so each occurrence resolves through the
-- row for its own namespace. The fixture exercises that separation.
public export data Ns =
  | NsType
  | NsIface
  | NsMethod
  | NsCtor
  | NsField
  | NsValue
  | NsEffect
  deriving (Eq, Ord, Debug)

-- ── The origin half of an identity: NO "unresolved" inhabitant (§8 I6.3) ───
-- `TyConOrigin` has THREE inhabitants and one of them, `OriginUnresolved`,
-- is a PIPELINE-STAGE MARKER rather than an identity (see its doc-comment
-- above).  `IdentOrigin` is the same fact minus that marker, and the absence
-- is the whole point: `docs/spec/DICT-SEMANTICS.md` §8 I6.3 requires that an
-- implementation of I4 "make the absent case **unrepresentable**", and
-- `resolve.mdk`'s consumer rule — *"NO predicate may compare two
-- `OriginUnresolved` heads equal, or treat one as matching anything"* — is
-- exactly what a key-rendering identity type would violate: an
-- `OriginUnresolved` renders to a CONSTANT, so every unresolved declaration
-- would collide with every other one in any table keyed by it.
--
-- ⚠️ This is NOT the `Option`-shaped origin §8 I6.3 forbids.  The forbidden
-- shape puts the optionality INSIDE the identity (`origin : Option String`),
-- so every cross-module predicate must decide per call site what `None`
-- means.  Here the origin field of an `Ident` is TOTAL — an `Ident` always
-- names a real module or the language — and the `Option` sits on the
-- CONVERSION (`identOriginOf`), i.e. on the question "can this
-- `TyConOrigin` become an identity at all?".  That question is answered once,
-- at the boundary, and a site holding an `OriginUnresolved` cannot construct
-- an `Ident` to smuggle past it.
--
-- A module-graph driver stamps each declaration `OriginModule <id>`; a flat
-- driver (`FrontFile`) stamps nothing, so its user declarations carry
-- `OriginUnresolved`.  `identOriginOf` answers `None` for that, for a head
-- nothing declared, and for the empty module id the core/prelude pass and bare
-- test drivers pass; a consumer that needs an identity for that pass names the
-- module `core`.
--
-- `IdentBuiltin` mirrors `OriginBuiltin`: the reserved origin of something
-- the LANGUAGE provides rather than a module (§8 I6.2 (a)).  `IdentModule
-- mid` is meant to carry a NON-EMPTY module id — I6.3's other half, "an
-- identity whose module component is empty is not well-formed".
--
-- ⚠️ BOTH HALVES ARE ENFORCED BY THE TYPE, and the second half is why this
-- declaration is `export data` and NOT `public export data`.  Dropping the
-- "unresolved" inhabitant was always a fact about the type: no `IdentOrigin`
-- exists for it, full stop.  Non-emptiness is weaker with `public`
-- constructors: `IdentModule ""` is then spellable by hand, two
-- such origins minted in UNRELATED modules compare `Eq`-equal and render
-- to ONE key, and only a doctest in `types/registry.mdk` stands between that
-- and a silent cross-module collision.  A doctest is not an invariant.  So
-- the constructors are MODULE-PRIVATE and `identOriginOf` below is the
-- only way to obtain an `IdentOrigin` at all: it rejects `""`, therefore no
-- `IdentOrigin` in the program has an empty module component, therefore no
-- `Ident` does either.  §8 I6.3's "make the absent case unrepresentable" now
-- holds for BOTH halves structurally, rather than for one half structurally
-- and the other by test.
--
-- ⚠️ CONSEQUENCE: nothing outside this file may pattern-match an
-- `IdentOrigin`.  `identOriginFold` below is the eliminator, and it is total
-- and sentinel-free — a consumer says what a builtin origin renders to and
-- what a module origin renders to, and cannot forget that there are two
-- cases.  `types/registry.mdk`'s `originTag`/`originModuleOf` are written
-- against it; that is the whole cost, measured at ONE accessor.
-- lint-disable-next-line rule-clone-type
export data IdentOrigin =
  | IdentBuiltin
  | IdentModule String
  deriving (Eq, Ord, Debug)

-- The ONLY eliminator for an `IdentOrigin`, since the constructors above are
-- module-private.  Total by construction: a consumer supplies the builtin
-- answer and the module answer, so it cannot fall through to a sentinel or
-- forget an inhabitant.  A third inhabitant added here would break every
-- consumer at COMPILE time, which is the point.
export
identOriginFold : a -> (String -> a) -> IdentOrigin -> a
identOriginFold onBuiltin _ IdentBuiltin = onBuiltin
identOriginFold _ onModule (IdentModule mid) = onModule mid

-- The one TOTAL mint, and the reason it is safe to be total: the builtin
-- origin has no module component, so there is no well-formedness question to
-- answer — `identOriginOf OriginBuiltin` can never be `None`.  A site that
-- statically KNOWS it is naming something the language provides (a prelude
-- tycon) uses this instead of unwrapping an `Option` that cannot be `None`.
-- There is deliberately NO total counterpart for the module case: `""` is
-- exactly what must stay unrepresentable, so a module origin is only ever
-- obtainable from `identOriginOf`, which checks.
export
identOriginBuiltin : IdentOrigin
identOriginBuiltin = IdentBuiltin

-- `(namespace, origin, name)` — the full identity of a declaration, or of an
-- occurrence naming one.
--
-- ⚠️ NO `Display` derivation, deliberately.  A derived `Display` would print
-- the constructor spelling, and the moment a diagnostic interpolated an
-- `Ident` that spelling would become user-facing text nobody chose.  How an
-- identity is RENDERED to a user (module-qualified? bare? which of the six
-- namespaces named?) is A-2.8's decision, made when the first diagnostic
-- needs it.  `Debug` is derived because `debug` is already understood to be
-- developer output, and it is what makes an `Ident` printable in a probe.
--
-- This constructor stays `public` on purpose even though `IdentOrigin`'s do
-- not.  The well-formedness question is entirely about the ORIGIN, and that
-- is where it is now answered: there is no ill-formed `IdentOrigin` to put in
-- this field, so there is no ill-formed `Ident` to build out of one.  Keeping
-- `Ident` matchable is what lets `types/registry.mdk` render a key and lets
-- every later A-2 conversion destructure an identity without a per-field
-- accessor tax, at zero cost to the invariant.
public export data Ident = Ident Ns IdentOrigin String deriving (Eq, Ord, Debug)

-- The package root a module's file was found under: the stdlib's, a search
-- root's (its canonical path), or a declared dependency's (its name and
-- canonical root).
public export data ModuleHome =
  | StdlibHome
  | RootHome String
  | DependencyHome String String
  deriving (Eq, Ord, Debug)

-- A module: one file.  `ModuleAt home segments` names it by its home and its
-- path below that root, one segment per directory and the file's stem last;
-- `ModuleFile path` names it by its canonical path, for a file whose dotted
-- spelling another module of its load could have, or that no root holds.
-- Only the loader (`driver/loader.mdk`) mints one, from the file and the
-- load's fixed scope, so two files never share an id.  One file has one id
-- per load, the entry included, except a file reached through two symlinks
-- that leave every root.
public export data ModuleId =
  | ModuleAt ModuleHome (List String)
  | ModuleFile String
  deriving (Eq, Ord, Debug)

-- The string every stage after the loader keys a module on, injective over
-- the ids of one load.  A `ModuleAt` is its dotted spelling, a dependency's
-- prefixed with the dependency's name; the loader mints a `ModuleAt` only
-- when no other module of the load could be spelled the same way.  A
-- `ModuleFile` is its path: it starts with `/`, so no `import` can write it
-- and it never equals a dotted spelling.
export
moduleKey : ModuleId -> String
moduleKey (ModuleAt (DependencyHome name _) segments) =
  join "." (name :: segments)
moduleKey (ModuleAt _ segments) = join "." segments
moduleKey (ModuleFile path) = path

-- The ONE total conversion from the pipeline-stage-marked `TyConOrigin` to an
-- identity origin.  `None` means "this thing has no identity yet" and the
-- caller MUST handle it — that is the visibility §8 I6.3 asks for, in place
-- of a silent collision inside a key renderer.
--
-- Two `None` cases, both honest absence:
--   * `OriginUnresolved` — no identity was acquired (unbound name, or a flat
--     driver with no module graph).  See `TyConOrigin` above.
--   * `OriginModule ""` — I6.3: `""` is a sentinel meaning "origin not
--     recorded", never an identity.  Refusing it here means no `Ident` can
--     carry it, so no later unit has to re-litigate the empty-id question at
--     its own call site.
export
identOriginOf : TyConOrigin -> Option IdentOrigin
identOriginOf OriginUnresolved = None
identOriginOf OriginBuiltin = Some IdentBuiltin
identOriginOf (OriginModule mid) =
  if mid == "" then None else Some (IdentModule mid)

-- The convenience form every conversion site will actually want: build an
-- identity from the `(namespace, TyConOrigin, name)` triple a table's writer
-- already has in hand, or `None` if that origin is not an identity.
export
mkIdent : Ns -> TyConOrigin -> String -> Option Ident
mkIdent ns origin name = map (io => Ident ns io name) (identOriginOf origin)

-- The module an identity is declared in; the language's own (builtin) origin
-- reads as `core`, the module that declares what the language provides.
export
identModule : Ident -> String
identModule (Ident _ origin _) = identOriginFold "core" (m => m) origin

-- ── RE-HOMED FROM `types/registry.mdk` (oracle-identity family
-- leaf L1).  MECHANICAL RE-HOME, bodies unchanged: `frontend/exhaust.mdk`'s
-- constructor oracle now keys `typeCtors` by declaration identity, and
-- `frontend` may not import `types` — so `TabKey` and its five combinators
-- live beside the `Ident`/`Ns`/`TyConOrigin` they are built from.  The
-- RENDERER (`tabKeyRender`) deliberately STAYS in `types/registry.mdk`: it
-- reaches `support/util.lenKey`, which imports `support/ordmap`, and this
-- file has ZERO imports and keeps them.

-- ── TabKey: the key for a table that KEEPS its assoc-list representation ──
-- The three registries above replace a table's REPRESENTATION as well as its
-- key. `TabKey` is for the conversions that must keep the assoc list and
-- change ONLY the key; the universe alias and data-param-kind tables
-- (`types/typecheck.mdk`) are the first of them.
-- Two independent reasons, both measured or cited rather than asserted:
--
-- ⚠️ "THE CONVERSIONS THAT KEEP THE ASSOC LIST" IS WHY THIS TYPE EXISTS, NOT
-- THE SET OF THINGS THAT USE IT — and that set grows. `HeadKey` below embeds a
-- `TabKey` as its declaration half and is not an assoc-list conversion at all.
-- Derive the users rather than reading them off this paragraph:
--
--   grep -nw TabKey compiler/types/*.mdk | grep -vE ':[[:space:]]*--'
--
--   * ALLOCATION. A key projection that mints a fresh value on every LOOKUP is
--     REJECTED here. Those two tables are read
--     from `fromAstTypeApp`/`fromAstTypeE`/`headRemainingKinds` — once or more
--     per type-application node of every signature the elaborator meets —
--     inside `medaka check`, which `compiler/AGENTS.md` measures as GC-BOUND
--     (libgc 62% of a real `check`, no `mdk_` symbol above 0.8%). That file's
--     "the exception that IS one" section is this exact shape: migrating a
--     `List` scan whose KEY PROJECTION ALLOCATES measured 9.33×–14.96× MORE
--     allocation at every n tested, with no crossover, and BOTH perf CI arms
--     structurally blind to it.
--     ⚠️ **`TabKey` COMPARISON allocates nothing — true, and beside the
--     point: comparison was never where allocation moved, the MINT is.**
--     `tabKeyOf` → `mkIdent` → `identOriginOf` allocates on the way (an
--     `Option (IdentModule mid)`, the `map` closure over it, the `Ident`
--     record, the `Some`/`None`, then the `TkIdent`/`TkBare` wrapper) every
--     time a caller mints a key — and the two hottest readers
--     (`fromAstTypeApp`, `headRemainingKinds`, `types/typecheck.mdk`) each
--     minted it TWICE per node, once per table lookup, until hoisted to a
--     single shared binding. The design chosen here
--     is cheaper than `Registry`'s render-per-LOOKUP cost (paid every call,
--     uncached), not free — price the alternative that was rejected AND the
--     one that was picked, not only the former.
--   * ENUMERATION ORDER. See the "NO ordered/insertion-order enumeration"
--     bullet below: `rejectCyclicAliases` + `emitCyclicAliasErrors`
--     (`types/typecheck.mdk`) depend on the alias table's enumeration order,
--     and that bullet names A-2.3's PR as the place to answer it. Keeping the
--     list answers it by construction — the order is the one that was there.
--
-- ⚠️ `TkBare` is NOT a fallback the identity path may reach. It is the key an
-- identity-LESS site mints, and `tabKeyEq` never equates it with a `TkIdent`,
-- so a module-path lookup can neither hit nor be hit by a bare-name row. That
-- separation is the whole point: a `TkIdent`-keyed lookup that misses MISSES,
-- exactly as a bare-name lookup misses today for a builtin.
--
-- `TkBare` carries its `Ns` for the same reason `Ident` does — so that a
-- future table holding more than one namespace cannot collide a bare type
-- name with a bare method name of the same spelling.
public export data TabKey =
  | TkIdent Ident
  | TkBare Ns String
  deriving (Eq, Ord, Debug)

-- The ONE total mint. `mkIdent` answers "does this origin carry identity?";
-- `None` is honest absence (an `OriginUnresolved` head on the flat/
-- single-file driver path, or the `OriginModule ""` §8 I6.3 refuses), and it
-- lands in the `TkBare` half rather than being smuggled into a shared key.
export
tabKeyOf : Ns -> TyConOrigin -> String -> TabKey
tabKeyOf ns origin name = match mkIdent ns origin name
  Some ident => TkIdent ident
  None => TkBare ns name

-- The BARE name inside a key, for the residual consumers that genuinely ask a
-- name question rather than an identity question (`noImplHint`'s
-- "is any user-declared type called this?"). Marked at each such call site; it
-- never feeds a lookup key.
export
tabKeyName : TabKey -> String
tabKeyName (TkIdent (Ident _ _ name)) = name
tabKeyName (TkBare _ name) = name

-- Monomorphic and short-circuiting on purpose (`compiler/AGENTS.md`): this
-- runs once per entry scanned, on every type-application node.
--
-- ⚠️ NAME FIRST, deliberately — the derived `Eq` would compare in FIELD order
-- (`Ns`, then `IdentOrigin`, then name), which is the least discriminating
-- order available here: within one of these tables every entry shares the
-- namespace and many share a module id, so a name-last comparison does the
-- two cheap-but-useless compares before the one that actually decides. The
-- derived instance is still kept for the doctests below.
export
tabKeyEq : TabKey -> TabKey -> Bool
tabKeyEq (TkIdent (Ident ns1 o1 n1)) (TkIdent (Ident ns2 o2 n2)) =
  n1 == n2 && ns1 == ns2 && o1 == o2
tabKeyEq (TkBare ns1 n1) (TkBare ns2 n2) = n1 == n2 && ns1 == ns2
tabKeyEq _ _ = False

-- `lookupAssoc`'s `TabKey`-keyed peer: FIRST match wins, so a prepend still
-- shadows (the ordering every reader of those two tables assumes — the
-- module's own decls are registered as a front overlay over the accumulated
-- universe).
export
lookupTab : TabKey -> List (TabKey, v) -> Option v
lookupTab _ [] = None
lookupTab k ((k2, v) :: rest) =
  if tabKeyEq k k2 then Some v else lookupTab k rest

-- 🚨 A BARE-NAME MEMBERSHIP TEST, AND IT IS NOT A LOOKUP. It answers "does
-- SOME entry carry this name, under any identity?" and returns no value, so
-- it cannot select the wrong module's row — there is no row to select. Its
-- one consumer is a diagnostic HINT (`noImplHint`, `types/typecheck.mdk`),
-- which asks whether a name is user-declared at all in order to decide
-- whether "add `deriving`" is applicable advice.
export
tabHasName : String -> List (TabKey, v) -> Bool
tabHasName _ [] = False
tabHasName n ((k, _) :: rest) = tabKeyName k == n || tabHasName n rest

-- ── the TYPE-HEAD comparison seam (#1111 Stage A-2 unit A-2.10) ─────────────
-- The ONE rule every "are these two type heads the SAME TYPE?" test in
-- `types/typecheck.mdk` is written against — `unifyN`, `cohGoR`, `cohStep`,
-- `cohEqR`, `matchStep`, `monoSameGiven`.  Stage A-1 landed the identity
-- CARRIER on `Ty.TyCon`/`Mono.TCon`; until this unit every one of those sites
-- bound the origin to `_` and compared the NAME alone, which is what made
-- #1208/#1209 (two modules' unrelated same-named types unify, silently, exit 0)
-- and what made a key computed from that field not a function of the type at
-- all — which is why the dispatch-key half of A-2 had to ship spelling-keyed.
--
-- 🚨 THE RULE IS THE EXACT INVERSE OF `ifaceIdMatches` / `tabKeyEq`, AND THAT
-- IS DERIVED, NOT AN OVERSIGHT.  Those two answer a LOOKUP question ("which
-- row does this key select?"), where a MISS is loud and safe (`No impl of …`,
-- `Unknown type …`) and a false HIT is silent wrongness — so absence must never
-- match, not even itself (`tabKeyEq _ _ = False` across the two `TabKey`
-- constructors, in BOTH directions).  This one answers an ACCEPTANCE question
-- ("may this program be typed?"), where the safe direction INVERTS: a false
-- REJECT refuses a valid program — loud, and a severity INCREASE by AGENTS.md's
-- ladder — while a false ACCEPT is the status quo the arc is draining.  Absence
-- must therefore be conservative in both, and "conservative" means opposite
-- things.  Copying `tabKeyEq`'s shape here rejects the compiler's own prelude:
-- measured on this tree before the rule was written, `stringLength "xy" < 2`
-- reaches `unifyN` as `Int`(no identity, extern-sourced) ~ `Int`(`OriginBuiltin`).
--
-- ⚠️ THE CANONICAL STATEMENT OF THE CONSUMER RULE LIVES IN `frontend/resolve.mdk`
-- (the `RESIDUAL INHABITANT` block, which this file's carrier comment cites as its
-- authority), AND THIS UNIT FALSIFIED THE VERSION WRITTEN THERE.  It read "NO
-- predicate may compare two `OriginUnresolved` heads equal, or treat one as
-- matching anything" — `tyConIdsConflict` below does BOTH, correctly.  That
-- statement has been split there by decision class (lookup vs acceptance) rather
-- than patched here; reconciling one site and leaving the twin standing is the
-- exact defect this unit fixed in `types/typecheck.mdk`'s `Mono` comment, so both
-- are now reconciled.  Change either half in ONE place: this one.
--
-- SO: an ABSENT origin makes NO CLAIM, and two heads CONFLICT only when both
-- carry an identity and the identities differ.  Stated honestly: within the
-- identity-less population this is operationally a wildcard, and §8 I6.3 is
-- right that that is not a resting place.  What it is NOT, and what I6.3's
-- prohibition is actually about, is a wildcard IDENTITY: this predicate mints
-- no `Ident`, selects no row, names no bucket, and is only ever consulted AFTER
-- the name has already matched.  `identOriginOf` is still the sole gate to an
-- `Ident` and still refuses — including for `OriginModule ""`, which is why
-- this routes through it instead of hand-rolling a `TyConOrigin` equality that
-- would compare the I6.3 empty id as a value.
--
-- ⚠️ THE RESIDUAL IS A SUPPLY GAP, AND CLOSING IT STRENGTHENS THIS RULE WITH NO
-- FURTHER EDIT — that is the property that makes the transitional shape
-- acceptable rather than a second sentinel.  ONE population has no identity
-- today: the FLAT/loader-less driver's own user module (#1115 / E-1 —
-- a flat driver has no module id to give it).  When a producer starts
-- supplying an origin, `identOriginOf` stops answering `None` for it and this
-- predicate becomes strict equality on that population automatically.  At total
-- supply it IS strict equality, which is I6.3's target state.
--
-- ✅ THE OTHER POPULATION IS CLOSED, AND THAT IS THE "NO FURTHER EDIT" CLAIM
-- OBSERVED RATHER THAN PREDICTED.  `stdlib/runtime.mdk`'s EXTERN signatures used
-- to reach a `Scheme` without entering the stamping walk on EITHER arm; #1280
-- moved the walk inside `externSchemes` (`types/typecheck.mdk`), under
-- the prelude rung (`externSchemes`' comment owns the derivation of why
-- that scope and not a uniform one).  NOTHING IN THIS FILE CHANGED, and #1279 —
-- the bridge below — went from `check` exit 0 with zero diagnostics to a
-- `T-TYPE-MISMATCH` naming both modules.  A probe walking every extern signature
-- after the walk reported ZERO surviving `OriginUnresolved` heads on the four
-- user-facing driver verbs (flat/module × check/run); stubbing the walk made it
-- report hundreds, so the measurement could fail.  ⚠️ It is total on THOSE arms
-- only: the prelude-FLATTENED internal passes have no prelude boundary and so
-- leave `Option`/`Ordering`/`Result` absent — symmetrically, since the flattened
-- prelude's own declarations are unstamped there too (`externSchemes`' comment
-- carries that derivation and the call-site list).
--
-- 🚨 ABSENCE **COULD** BRIDGE TWO DISTINCT IDENTITIES — #1279, MEASURED, DRAINED
-- BY #1280.  This stays because the MECHANISM is starved, not repealed:
-- unification LINKS, so `a ~ T@absent` then `a ~ T@core` then `a ~ T@evil` still
-- accepts a pairing the DIRECT comparison refuses, for ANY head that reaches a
-- comparison with no identity.  What #1280 removed is the SUPPLY that produced
-- the absent middle head in the one measured repro; population (a) can still
-- furnish one, and no experiment here establishes that no other shape can.  What
-- was measured on this tree, before and after:
--   * the DIRECT form was already CLOSED — `unwrapEvil (Some 1)`, where
--     unwrapEvil takes another module's own `Option`, is rejected with a
--     `T-TYPE-MISMATCH` naming both modules;
--   * the INDIRECT form was NOT.  `mid = stringIndexOf "zz" "a"` gave an
--     `Option Int` head with NO origin; `isSome mid` linked it to `Option@core`,
--     `unwrapEvil mid` to `Option@evil`, and `check` exited 0 with ZERO
--     diagnostics (`run` printed `False`, then died with
--     `E-NONEXHAUSTIVE-MATCH`).  It is now rejected.  The must-fail fixture is
--     deleted, per that gate's own drain instruction; the permanent regression
--     leg is `1280/reject-absent-origin-bridge` in
--     `test/diff_compiler_check_cli_modules.sh`.
--
-- A second present identity for one of population (b)'s names is ordinary: any
-- module may declare its own `Option`, `Ordering` or `Result`, which shadows the
-- prelude's type where it is declared or imported (#3465).  What keeps an
-- identity-less middle head from bridging the two is the SUPPLY side (#1280): an
-- extern no longer lends a head without an origin.  Only the one repro was run,
-- before and after; nothing here measures whether another route to an
-- identity-less middle head exists.
--
-- ⚠️ NOT A REGRESSION FROM A-2.10, either.  Pre-A-2.10 `unifyN`'s `TCon`/`TCon`
-- arm was `a == b`, so both forms were accepted; that unit closed the direct one
-- and left the bridge, and #1280 closed the bridge by supply — neither is a change
-- to this predicate, which is the "closing the supply gap strengthens this rule
-- with no further edit" property, now observed rather than promised.
--
-- ⚠️ Re-derive the extern population's name set rather than trusting any list; a
-- new extern naming a further prelude type moves it, and it is what
-- `externSchemes`' prelude answer has to keep covering.  The command is
--   grep -E '^extern ' stdlib/runtime.mdk | sed -E 's/--.*$//; s/<[^>]*>//g' \
--     | grep -oE '\b[A-Z][A-Za-z0-9_]*' | sort -u
-- In population (a) nothing in the user module has an identity at all, so it
-- supplies no second identity of its own.
--
-- ⚠️ `TRigid` is deliberately NOT routed here and needs no arm: it carries no
-- origin by construction (§8 I6.1 ∧ I6.3's corollary), so the cross-population
-- `TCon`/`TRigid` arms would compute "no conflict" and answer exactly what
-- their present name-only test answers.  That a rigid can spell a built-in head is
-- §8 I6.2(b), a different clause; no accepted program writes such a rigid.
--
-- 🚨 THIS RULE IS ONLY AS CORRECT AS THE IDENTITY SUPPLY AT EACH PRODUCER, AND
-- A WRONG SUPPLY BECOMES A FALSE REJECT.  Measured, not predicted: #1256's
-- fixture is a valid program that this unit turned from `exit 0` into `Type
-- mismatch: Cfg vs Cfg`.  Nothing about the comparison is wrong there — the
-- *supply* is.  A record table keyed by the bare type name and last-write-wins
-- across the import graph hands back a `RecordInfo` whose head is a perfectly
-- well-formed identity belonging to another module.  While nothing reads the
-- field, the two `Cfg`s are interchangeable and the program merely computes with
-- the wrong field types; with this rule the program is refused.
--
-- The class, stated so the next site is recognised rather than rediscovered:
-- **a table keyed by a BARE NAME that STORES a type head is an identity-supply
-- defect, and this rule converts each one from a silent wrong answer (S0) into
-- a loud wrong rejection (S1).**  That is the direction `AGENTS.md`'s severity
-- ladder calls progress, and it is NOT a fix.  The constructor and record
-- populations are keyed by declaration identity (`SpellingPop`) for this reason.
export
sameTyConHead : String -> TyConOrigin -> String -> TyConOrigin -> Bool
sameTyConHead n1 o1 n2 o2 = n1 == n2 && not (tyConIdsConflict o1 o2)

-- True iff BOTH origins are identities and they name DIFFERENT declarations.
-- The last clause is absence-makes-no-claim, derived above: an origin
-- `identOriginOf` refuses (`OriginUnresolved`, `OriginModule ""`) conflicts with
-- nothing.  The clauses read the origins directly: this runs on every
-- comparison of two type heads, and comparing two `identOriginOf` results
-- builds four cells a call.
tyConIdsConflict : TyConOrigin -> TyConOrigin -> Bool
tyConIdsConflict OriginBuiltin (OriginModule mid) = mid /= ""
tyConIdsConflict (OriginModule mid) OriginBuiltin = mid /= ""
tyConIdsConflict (OriginModule m1) (OriginModule m2) =
  m1 /= "" && m2 /= "" && m1 /= m2
tyConIdsConflict _ _ = False

public export data Ty =
  -- `tyConOrigin` is the #1110 identity carrier described above; it is stripped
  -- by every renderer, so structural dumps and printed source are byte-identical
  -- to the pre-#1110 tree.
  --
  -- The tyCon PREFIX on all three field names is LOAD-BEARING, not style.
  -- Field names are a PROGRAM-GLOBAL namespace, and a record field whose name
  -- another module's record also uses AT A DIFFERENT INDEX makes the native
  -- emitter read the wrong slot — `medaka run` stays correct while the BUILT
  -- binary aborts with `E-NONEXHAUSTIVE-MATCH`.  The collision is concrete, not
  -- hypothetical: naming this record's fields `name`/`loc`/`origin` puts a plain
  -- `loc` at index 1, while `Finding`'s `loc` (`tools/lint.mdk`) sits at index 3.
  -- Nothing in `compiler/` reads `Ty`'s fields at all, yet `medaka lint --cache`
  -- does read `f.loc` (`encLoc`, `tools/lint_cache.mdk`), so that is where the
  -- mis-resolved slot surfaces — and `diff_compiler_lint_cache` is the only gate
  -- covering it.  So: prefix every field on a widely
  -- imported AST node, and never add a bare `name`/`loc`/`kind`/`id` field here.
  --
  -- ⚠️ THIS FILE DOES NOT YET FOLLOW THAT RULE, and the exception is
  -- grandfathered, not a counter-argument.  `DImpl`'s `iface`@1 already collides
  -- with `Predicate`'s `iface`@0 (`types/typecheck.mdk`), and `DInterface`'s
  -- `name`@2 with `Rule`'s `name`@0 (`tools/lint.mdk`) — same shape as the
  -- `loc` collision above, live in the tree today, latent only because no
  -- reachable site accesses those fields on a receiver the emitter mis-resolves.
  -- They predate #1110 and are tracked with the full field-table enumeration in
  -- #1216; renaming them is that issue's business, not this carrier's.  Read
  -- the rule as "do not ADD to the exposure", not as a description of the file.
  --
  -- 🚨 Match it as a PARTIAL record pattern naming only the fields you want —
  -- `TyCon { tyConName = n }`.  A partial pattern already tolerates fields added
  -- later (`desugarPat`/`lookupRecField`, `frontend/exhaust.mdk`, fill every
  -- unmentioned field with `PWild`), so the `...` rest marker buys NOTHING here.
  -- It no longer COSTS anything either: the `desugarPat _ (PRec _ _ True) =
  -- PWild` arm that collapsed a `...` pattern to a CATCH-ALL was REMOVED by
  -- `S-record-pattern-identity` (#1217/#1462).  The one live arm is
  -- `desugarPat oracle (PRec name fields _)` (`frontend/exhaust.mdk`), which
  -- lowers the open form to a constructor-tagged row like any other record
  -- pattern.  Prefer the partial form for legibility, not for safety.
  --
  -- ✅ THE OTHER HALF OF #1217 IS FIXED TOO.  A record pattern matches by
  -- CONSTRUCTOR first and by label set second — see the full mechanism in the
  -- `Decl` comment below, which is the authoritative statement.  `TyCon` is the
  -- sole record-form constructor of `Ty`, so it never had siblings to be
  -- confused with in the first place; post-carrier that is no longer what makes
  -- it safe.  `TyCon {}` — naming zero labels — matches ONLY `TyCon`, and the
  -- same now holds for a bare `{}` pattern on any type WITH siblings.  An
  -- earlier version of this paragraph asserted the opposite and ~50 sites and
  -- one PR were written on it; the "name a discriminating label" discipline it
  -- urged is now defensive style, not a correctness requirement.
  | TyCon {
    tyConName : String,
    tyConLoc : Option Loc,
    tyConOrigin : TyConOrigin,
  }
  | TyVar String
  | TyApp Ty Ty
  | TyFun Ty Ty
  | TyTuple (List Ty)
  | TyEffect (List EffAtomTy) (List String) Ty
  | TyConstrained (List Constraint) Ty
  -- An arrow-domain binder `(path : String)`: names the argument so an effect
  -- atom `<FileRead path>` or a qualifier `@path` further right can refer to
  -- its authority.  Only ever the domain of a `TyFun`; the parser rejects it
  -- elsewhere.  Carries no identity: the name is lexical to its signature.
  -- The optional atom is a written domain, `(dir : String @Store)`: the label
  -- whose domain the binder's authority is drawn from, so a signature that
  -- performs nothing can still qualify by it.  It names the BINDER's domain,
  -- never a qualifier on the argument's type; its parameter is always `EPTop`.
  | TyNamed String Ty (Option EffAtomTy)
  -- An explicit authority qualifier `String @p`: the value's domain-directed
  -- abstraction is bounded by the authority `p` names.  `p` must be bound by a
  -- `TyNamed` to its left (or a data parameter); resolve checks that.  A
  -- joined qualifier `String @(a | "b.com/*")` writes several terms, names
  -- (`EPName`) and domain literals, and is bounded by their join, so the terms
  -- are a list of one or more.  The span is the qualifier's own, from the `@`,
  -- so a diagnostic about a term it writes points there; `None` for a
  -- qualifier a tool synthesises.
  | TyQual Ty (List EffParamTy) (Option Loc)
  -- A row/grade written BARE in a type-ARGUMENT slot (#997), e.g. the
  -- `<Stdout>` of `Async <Stdout> Unit`.  Distinct from `TyEffect` — which
  -- always WRAPS an inner type (`<Stdout> Unit` meaning "Unit, performing
  -- Stdout") — because a bare row-argument atom wraps nothing: there is no
  -- inner type to distinguish "no wrapped type" from "wrapped type happens
  -- to be Unit", so a real constructor is required rather than a filler Ty
  -- (a filler is print-ambiguous with a genuine wrapped type of the same
  -- shape, e.g. `Foo (<Stdout> Unit)` where `Unit` is a real payload type).
  | TyRow (List EffAtomTy) (List String) (Option Loc)
  -- An authority term written in an `Authority`-kinded type-ARGUMENT slot:
  -- the top `*` (`Handle *`), a domain literal (`Handle "config/*"`), a set
  -- or a product, spelled exactly as an atom's parameter is, or a join of
  -- terms, `Handle ("a/*" | p)`, whose names are `EPName`s.  A bare name in
  -- that slot is a `TyVar`, and a join of names only is a `TyRow`; the slot's
  -- declared kind is what makes either an authority rather than a type
  -- variable or a row, as an `Effect` slot does for a row.  Never appears
  -- outside such a slot: elaboration diagnoses it.
  | TyAuth (List EffParamTy) (Option Loc)

-- One written effect atom: a label, the identity of the `effect` declaration
-- it names (acquired by resolve, `OriginBuiltin` for the language's own
-- labels, `OriginUnresolved` until then), and its parameter.  Two modules'
-- same-spelled labels are two atoms; the spelling is never the key.  The field
-- prefix `eat` is the program-global-field-namespace discipline `TyCon`'s
-- comment explains.
public export data EffAtomTy = EffAtomTy {
  eatLabel : String,
  eatOrigin : TyConOrigin,
  eatParam : EffParamTy,
  -- the atom's own span, so a diagnostic about the label or its parameter
  -- (an ambiguous or unknown label, an unbound authority name) points at the
  -- atom rather than at the enclosing expression; `None` for an atom a tool
  -- synthesises
  eatLoc : Option Loc,
  -- a binder's written domain spelled `@L*`: the binder ranges over the
  -- domain's patterns only (EFFECTS-SEMANTICS §4.1). Always `False` on an
  -- atom a row writes.
  eatPattern : Bool,
}

-- The written parameter of an effect atom.  A bare label is the domain's top;
-- a literal is a Prefix pattern (or an FFI library name); a name refers to an
-- authority binder in scope (`(path : String) -> <FileRead path> …`); a set
-- and a product are the Set and Product domain literals.  There is no hole
-- form: the quoted underscore is a parse error naming these forms.
public export data EffParamTy =
  | EPTop
  | EPLit String
  | EPName String
  | EPSet (List String)
  | EPProduct (List (String, EffParamTy))
  -- A qualifier's literal read in a named label's domain, `@FileRead "a/*"`.
  -- A qualifier names no label of its own, and a path, a program name and
  -- text each compare one pattern their own way (EFFECTS-SEMANTICS §4.1), so
  -- the label says which. The identity is the label's, acquired by resolve as
  -- an atom's is.
  | EPIn String TyConOrigin String

export
effAtomBare : String -> EffAtomTy
effAtomBare l = EffAtomTy {
  eatLabel = l,
  eatOrigin = OriginUnresolved,
  eatParam = EPTop,
  eatLoc = None,
  eatPattern = False,
}

-- The names a pattern binds, in source order.
export
patBoundNames : Pat -> List String
patBoundNames p = patNamesOnto p []

patNamesOnto : Pat -> List String -> List String
patNamesOnto (PVar x _ _) names = x :: names
patNamesOnto (PCon _ _ ps | PTuple ps | PList ps) names =
  patListNamesOnto ps names
patNamesOnto (PCons h t) names = patNamesOnto h (patNamesOnto t names)
patNamesOnto (PAs x _ _ p) names = x :: patNamesOnto p names
patNamesOnto (POr (p :: _) | PAnn p _ | PLoc _ p) names = patNamesOnto p names
patNamesOnto (PRec _ _ fields _) names = recPatNamesOnto fields names
patNamesOnto (PWild | PLit _ | PRng _ _ _ | POr []) names = names

patListNamesOnto : List Pat -> List String -> List String
patListNamesOnto [] names = names
patListNamesOnto (p :: rest) names =
  patNamesOnto p (patListNamesOnto rest names)

recPatNamesOnto : List RecPatField -> List String -> List String
recPatNamesOnto [] names = names
recPatNamesOnto ((RecPatField label _ _ None) :: rest) names =
  label :: recPatNamesOnto rest names
recPatNamesOnto ((RecPatField _ _ _ (Some p)) :: rest) names =
  patNamesOnto p (recPatNamesOnto rest names)

recPatFieldNames : RecPatField -> List String
recPatFieldNames (RecPatField label _ _ None) = [label]
recPatFieldNames (RecPatField _ _ _ (Some p)) = patBoundNames p

-- The names a pattern binds with the `BinderId` each carries, in `patBoundNames`
-- order.  An or-pattern contributes its first alternative's binders, whose ids
-- every later alternative shares.
export
patBinders : Pat -> List (String, BinderId)
patBinders p = bindersOnto p []

bindersOnto : Pat -> List (String, BinderId) -> List (String, BinderId)
bindersOnto (PVar x _ b) acc = (x, b) :: acc
bindersOnto (PCon _ _ ps | PTuple ps | PList ps) acc = bindersListOnto ps acc
bindersOnto (PCons h t) acc = bindersOnto h (bindersOnto t acc)
bindersOnto (PAs x _ b p) acc = (x, b) :: bindersOnto p acc
bindersOnto (POr (p :: _) | PAnn p _ | PLoc _ p) acc = bindersOnto p acc
bindersOnto (PRec _ _ fields _) acc = recBindersOnto fields acc
bindersOnto (PWild | PLit _ | PRng _ _ _ | POr []) acc = acc

bindersListOnto : List Pat -> List (String, BinderId) -> List (String, BinderId)
bindersListOnto [] acc = acc
bindersListOnto (p :: rest) acc = bindersOnto p (bindersListOnto rest acc)

recBindersOnto : List RecPatField ->
  List (String, BinderId) ->
  List (String, BinderId)
recBindersOnto [] acc = acc
recBindersOnto ((RecPatField label _ b None) :: rest) acc =
  (label, b) :: recBindersOnto rest acc
recBindersOnto ((RecPatField _ _ _ (Some p)) :: rest) acc =
  bindersOnto p (recBindersOnto rest acc)

-- The names a pattern binds, in source order (`PRec` puns included).
export
patBindings : Pat -> List String
patBindings = patBoundNames

-- Whether [p] contains an or-pattern anywhere.
export
patHasOr : Pat -> Bool
patHasOr (POr _) = True
patHasOr (PCon _ _ ps) = any patHasOr ps
patHasOr (PCons a b) = patHasOr a || patHasOr b
patHasOr (PTuple ps) = any patHasOr ps
patHasOr (PList ps) = any patHasOr ps
patHasOr (PAs _ _ _ p) = patHasOr p
patHasOr (PRec _ _ fields _) = any recFieldHasOr fields
patHasOr (PAnn p _ | PLoc _ p) = patHasOr p
patHasOr (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = False

-- Whether [p] holds a written type annotation (`PAnn`) anywhere.
export
patHasAnnot : Pat -> Bool
patHasAnnot (PAnn _ _) = True
patHasAnnot (PCon _ _ ps) = any patHasAnnot ps
patHasAnnot (PCons a b) = patHasAnnot a || patHasAnnot b
patHasAnnot (PTuple ps) = any patHasAnnot ps
patHasAnnot (PList ps) = any patHasAnnot ps
patHasAnnot (PAs _ _ _ p | PLoc _ p) = patHasAnnot p
patHasAnnot (POr ps) = any patHasAnnot ps
patHasAnnot (PRec _ _ fields _) = any recFieldHasAnnot fields
patHasAnnot (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = False

recFieldHasAnnot : RecPatField -> Bool
recFieldHasAnnot (RecPatField _ _ _ (Some p)) = patHasAnnot p
recFieldHasAnnot _ = False

-- The types [p]'s annotations write, outermost first.
export
patAnnotTys : Pat -> List Ty
patAnnotTys (PAnn p t) = t :: patAnnotTys p
patAnnotTys (PCon _ _ ps) = flatMap patAnnotTys ps
patAnnotTys (PCons a b) = patAnnotTys a ++ patAnnotTys b
patAnnotTys (PTuple ps) = flatMap patAnnotTys ps
patAnnotTys (PList ps) = flatMap patAnnotTys ps
patAnnotTys (PAs _ _ _ p | PLoc _ p) = patAnnotTys p
patAnnotTys (POr ps) = flatMap patAnnotTys ps
patAnnotTys (PRec _ _ fields _) = flatMap recFieldAnnotTys fields
patAnnotTys (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = []

recFieldAnnotTys : RecPatField -> List Ty
recFieldAnnotTys (RecPatField _ _ _ (Some p)) = patAnnotTys p
recFieldAnnotTys _ = []

recFieldHasOr : RecPatField -> Bool
recFieldHasOr (RecPatField _ _ _ (Some p)) = patHasOr p
recFieldHasOr _ = False

-- The or-pattern-free patterns [p] stands for, in the order a match tries them:
-- the alternatives left to right, and across several or-patterns the leftmost
-- one varying slowest.  A pattern with no or-pattern is its own one candidate.
-- Every candidate binds the same names under the same binder ids.
export
orCandidates : Pat -> List Pat
orCandidates p = if patHasOr p then orExpand p else [p]

-- How many candidates `orCandidates` would build for [p], counted without
-- building them; saturates at `orCountCeiling` so the count itself never overflows.
export
orCount : Pat -> Int
orCount (POr ps) = fold (n p => satAdd n (orCount p)) 0 ps
orCount (PCon _ _ ps) = orCountProduct ps
orCount (PCons h t) = satMul (orCount h) (orCount t)
orCount (PTuple ps) = orCountProduct ps
orCount (PList ps) = orCountProduct ps
orCount (PAs _ _ _ p) = orCount p
orCount (PRec _ _ fields _) = fold (n f => satMul n (recFieldCount f)) 1 fields
orCount (PAnn p _ | PLoc _ p) = orCount p
orCount (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = 1

-- The candidate count of a parameter list, as `paramCandidates` would build it.
export
orCountProduct : List Pat -> Int
orCountProduct ps = fold (n p => satMul n (orCount p)) 1 ps

recFieldCount : RecPatField -> Int
recFieldCount (RecPatField _ _ _ (Some p)) = orCount p
recFieldCount _ = 1

orCountCeiling : Int
orCountCeiling = 1000000

satAdd : Int -> Int -> Int
satAdd a b = min orCountCeiling (a + b)

satMul : Int -> Int -> Int
satMul a b = min orCountCeiling (a * b)

orExpand : Pat -> List Pat
orExpand (POr ps) = flatMap orExpand ps
orExpand (PCon c org ps) = map (PCon c org) (orProduct ps)
orExpand (PCons h t) =
  let ts = orExpand t
  flatMap (h2 => map (PCons h2) ts) (orExpand h)
orExpand (PTuple ps) = map PTuple (orProduct ps)
orExpand (PList ps) = map PList (orProduct ps)
orExpand (PAs x l bid p) = map (PAs x l bid) (orExpand p)
orExpand (PRec c org fields open) =
  map (fs => PRec c org fs open) (recFieldProduct fields)
orExpand (PAnn p t) = map (q => PAnn q t) (orExpand p)
orExpand (PLoc l p) = map (PLoc l) (orExpand p)
orExpand p = [p]

orProduct : List Pat -> List (List Pat)
orProduct [] = [[]]
orProduct (p :: ps) =
  let rest = orProduct ps
  flatMap (q => map (q :: _) rest) (orExpand p)

recFieldProduct : List RecPatField -> List (List RecPatField)
recFieldProduct [] = [[]]
recFieldProduct (f :: fs) =
  let rest = recFieldProduct fs
  flatMap (g => map (g :: _) rest) (recFieldCandidates f)

recFieldCandidates : RecPatField -> List RecPatField
recFieldCandidates (RecPatField n l bid (Some p)) =
  map (q => RecPatField n l bid (Some q)) (orExpand p)
recFieldCandidates f = [f]

-- The parameter lists a clause stands for, in try order, when its parameters
-- hold or-patterns; the leftmost parameter varies slowest.
export
paramCandidates : List Pat -> List (List Pat)
paramCandidates ps = if any patHasOr ps then orProduct ps else [ps]

-- Whether a match arm's pattern or one of its guard-bind patterns holds an
-- or-pattern.
export
armHasOr : Pat -> List Guard -> Bool
armHasOr pat guards = patHasOr pat || any guardHasOr guards

export
guardHasOr : Guard -> Bool
guardHasOr (GBind p _) = patHasOr p
guardHasOr (GBool _) = False

export
recFieldBindings : RecPatField -> List String
recFieldBindings = recPatFieldNames

export
letBindName : LetBind -> String
letBindName (LetBind n _ _ _) = n

-- The names a top-level declaration binds as a value with a body (a function
-- clause or a let group), looking through attributes.
export
declBinderNames : Decl -> List String
declBinderNames (DFunDef _ n _ _ _ _) = [n]
declBinderNames (DLetGroup _ binds) = map letBindName binds
declBinderNames (DAttrib _ d) = declBinderNames d
declBinderNames _ = []

export
variantName : Variant -> String
variantName (Variant n _) = n

export
fieldName : Field -> String
fieldName (Field n _) = n

-- The field types of a constructor, in order, positional or named.
export
variantFieldTys : Variant -> List Ty
variantFieldTys (Variant _ (ConPos tys)) = tys
variantFieldTys (Variant _ (ConNamed fs _)) = map fieldTyOf fs

fieldTyOf : Field -> Ty
fieldTyOf (Field _ t) = t

export
implMethodName : ImplMethod -> String
implMethodName (ImplMethod n _ _) = n

export
ifaceMethodName : IfaceMethod -> String
ifaceMethodName (IfaceMethod n _ _ _) = n

export
propParamName : PropParam -> String
propParamName (PropParam x _ _ _) = x

-- The parser expands a dotted record update, `{ e | a.b = v }`, to
-- `{ e | a = { e.a | b = v } }`.  Is this assignment such an expansion through
-- `base`?  The copies of `e` are told from an equal expression the user wrote by
-- their span, so an unlocated tree has none.
export
isPathThrough : Expr -> FieldAssign -> Bool
isPathThrough base (FieldAssign _ (ERecordUpdate (EFieldAccess copy _ _) _ _)) =
  sameSource base copy
isPathThrough _ _ = False

sameSource : Expr -> Expr -> Bool
sameSource (ELoc (a@(Loc _ line col endLine endCol)) _) (ELoc b _) =
  a == b && (line, col) /= (endLine, endCol)
sameSource (EFieldAccess a f _) (EFieldAccess b g _) = f == g && sameSource a b
-- Two expressions are compared, not one walked: any other shape is no copy.
-- lint-disable-next-line rule-walker-wildcard
sameSource _ _ = False

-- Peel transparent `ELoc` wrappers.
export
stripLocE : Expr -> Expr
stripLocE (ELoc _ e) = stripLocE e
stripLocE e = e

-- Whether a span is one the source has: a node a pass builds carries a zero-width one
-- (`noDeclLoc`), and so does every node of an unlocated parse.
isWrittenLoc : Loc -> Bool
isWrittenLoc (Loc _ line col endLine endCol) = line /= endLine || col /= endCol

-- [loc], when the source has it.
export
writtenLoc : Loc -> Option Loc
writtenLoc loc = if isWrittenLoc loc then Some loc else None

-- [p] placed at [loc], unless it has a place already or [loc] is not one.
export
placedPat : Loc -> Pat -> Pat
placedPat loc p =
  if holdsPlace p || not (isWrittenLoc loc) then p else PLoc loc p

-- Whether [p] has a place of its own or is an annotation, whose pattern has one.
export
holdsPlace : Pat -> Bool
holdsPlace (PVar _ _ _ | PAs _ _ _ _ | PAnn _ _ | PLoc _ _) = True
holdsPlace (PWild | PLit _ | PCon _ _ _ | PCons _ _ | PTuple _ | PList _ | POr _ | PRng _ _ _ | PRec _ _ _ _) =
  False

-- Where the source writes [p]; none for a pattern a pass built.
export
patLoc : Pat -> Option Loc
patLoc (PLoc loc _) = Some loc
patLoc (PVar _ loc _ | PAs _ loc _ _) = writtenLoc loc
patLoc (PAnn p _) = patLoc p
patLoc (PWild | PLit _ | PCon _ _ _ | PCons _ _ | PTuple _ | PList _ | POr _ | PRng _ _ _ | PRec _ _ _ _) =
  None

-- Peel [p]'s own place; the patterns inside it keep theirs.
export
stripLocP : Pat -> Pat
stripLocP (PLoc _ p) = stripLocP p
stripLocP p = p

-- [p] with no place anywhere in it: the bare shape the source spells, which a
-- reader that tests shapes and never reports a pattern's place (`lint`) takes.
export
dropPatPlaces : Pat -> Pat
dropPatPlaces (PLoc _ p) = dropPatPlaces p
dropPatPlaces (PCon c org ps) = PCon c org (map dropPatPlaces ps)
dropPatPlaces (PCons h t) = PCons (dropPatPlaces h) (dropPatPlaces t)
dropPatPlaces (PTuple ps) = PTuple (map dropPatPlaces ps)
dropPatPlaces (PList ps) = PList (map dropPatPlaces ps)
dropPatPlaces (PAs x l bid p) = PAs x l bid (dropPatPlaces p)
dropPatPlaces (POr ps) = POr (map dropPatPlaces ps)
dropPatPlaces (PRec c org fields rest) =
  PRec
    c
    org
    (map
      ((RecPatField n l bid sub) => RecPatField n l bid (map dropPatPlaces sub))
      fields)
    rest
dropPatPlaces (PAnn p t) = PAnn (dropPatPlaces p) t
dropPatPlaces (p@(PVar _ _ _ | PWild | PLit _ | PRng _ _ _)) = p

export
isWildPat : Pat -> Bool
isWildPat PWild = True
isWildPat _ = False

-- An effect declaration as the parser produces it: the resolver stamps its
-- declaring origin, so before resolve it carries none.
export
effectDeclUnstamped : Bool ->
  String ->
  Option String ->
  List (String, String) ->
  Option Loc ->
  Decl
effectDeclUnstamped pub name dom axes loc =
  DEffect pub name dom axes OriginUnresolved loc

export
effAtomWith : String -> EffParamTy -> EffAtomTy
effAtomWith l p = EffAtomTy {
  eatLabel = l,
  eatOrigin = OriginUnresolved,
  eatParam = p,
  eatLoc = None,
  eatPattern = False,
}

-- An atom as the parser reads it, with its span.
export
effAtomAt : String -> EffParamTy -> Loc -> EffAtomTy
effAtomAt l p loc = EffAtomTy {
  eatLabel = l,
  eatOrigin = OriginUnresolved,
  eatParam = p,
  eatLoc = Some loc,
  eatPattern = False,
}

-- The written spelling of an atom, given the string-literal escaper the caller
-- prints with.  One renderer, so the formatter, the doc generator, the route
-- key and the diagnostics all spell a parameter the way the parser reads it.
export
effAtomSurface : (String -> String) -> EffAtomTy -> String
effAtomSurface esc a = a.eatLabel ++ effParamSurface esc a.eatParam

-- A named argument's written domain as it follows the argument's type,
-- ` @Store` (or ` @Store*` for a pattern-ranging binder), or nothing when the
-- binder writes none.
export
binderDomainSurface : Option EffAtomTy -> String
binderDomainSurface (Some a) = " @\{a.eatLabel}\{patternMark a.eatPattern}"
binderDomainSurface None = ""

-- An authority term as an INDEX argument spells it (`Handle *`, `Handle
-- "config/*"`): the atom-parameter spelling without its leading space, and
-- `*` for the top a row would spell by omission.
export
authTermSurface : (String -> String) -> EffParamTy -> String
authTermSurface _ EPTop = "*"
authTermSurface esc p =
  let s = effParamSurface esc p
  stringSlice 1 (stringLength s) s

-- A written authority term, one or a join: `"config/*"`, `("a/*" | p)`.
export
authTermsSurface : (String -> String) -> List EffParamTy -> String
authTermsSurface esc [p] = match p
  -- A product's axes are space-separated, so as one term they are
  -- parenthesised to read back as one argument.
  EPProduct _ => "(" ++ authTermSurface esc p ++ ")"
  _ => authTermSurface esc p
authTermsSurface esc ps =
  "(" ++ join " | " (map (authTermSurface esc) ps) ++ ")"

-- A constructor's existential binders as written, space-separated:
-- `(p : Authority FileRead) (q : Authority Env)`.
export
ctorBindersSurface : List (String, KindAnn) -> String
ctorBindersSurface binders =
  join " " (map (b => "(\{fst b} : \{kindAnnSource (snd b)})") binders)

-- The same with a trailing space when non-empty, so the fields follow
-- directly: `AnyHandle (p : Authority FileRead) (Handle p)`.
export
ctorBindersSource : List (String, KindAnn) -> String
ctorBindersSource [] = ""
ctorBindersSource binders = ctorBindersSurface binders ++ " "

-- The parameter's spelling with its leading space; `""` for a bare label.
export
effParamSurface : (String -> String) -> EffParamTy -> String
effParamSurface _ EPTop = ""
effParamSurface esc (EPLit s) = " " ++ esc s
effParamSurface _ (EPName n) = " " ++ n
effParamSurface esc (EPSet xs) = " " ++ effSetSurface esc xs
effParamSurface _ (EPProduct []) = ""
effParamSurface esc (EPProduct axes) =
  " " ++ join " " (map (a => "\{fst a}=\{effAxisSurface esc (snd a)}") axes)
effParamSurface esc (EPIn l _ s) = " \{l} \{esc s}"

effAxisSurface : (String -> String) -> EffParamTy -> String
effAxisSurface esc (EPLit s) = esc s
effAxisSurface esc (EPSet xs) = effSetSurface esc xs
effAxisSurface _ (EPName n) = n
effAxisSurface _ EPTop = "*"
effAxisSurface _ _ = ""

effSetSurface : (String -> String) -> List String -> String
effSetSurface esc xs = "{" ++ join ", " (map esc xs) ++ "}"

-- Build a `TyCon` whose module identity has NOT been acquired yet (#1110).
-- This is the ONE producer of `OriginUnresolved`, and every construction site
-- in the tree currently goes through it — so `grep -rw tyConUnresolved` is the
-- exact worklist a later A-1 PR has to drain when resolve starts stamping
-- identity.  Kept as a helper rather than inlining the record literal so that
-- adding an identity field does not re-churn the construction sites the way a
-- partial record pattern already spares the match sites.
export
tyConUnresolved : String -> Option Loc -> Ty
tyConUnresolved n l =
  TyCon { tyConName = n, tyConLoc = l, tyConOrigin = OriginUnresolved }

-- Build a `TyCon` for a head the LANGUAGE provides rather than a module (#1110).
-- `DICT-SEMANTICS.md` §8 I6.2 (a): such a head has ONE program-global identity, so
-- it must NOT be stamped with whichever module happens to be under elaboration.
-- Two sites use it, and both are heads no user ever declares: the parser's tuple
-- type constructors (`(,)` … `(,,,,)` → `TyCon "__tupleN__"`) and typecheck's
-- synthesised scalar-route tag.  Resolve's origin stamper only ever fills in an
-- `OriginUnresolved` head, so a node built here is left alone by construction.
export
tyConBuiltin : String -> Option Loc -> Ty
tyConBuiltin n l =
  TyCon { tyConName = n, tyConLoc = l, tyConOrigin = OriginBuiltin }

-- an interface constraint `Iface arg…` on the LHS of a `=>` in a type.
--
-- `constraintOrigin` is the #1110 interface-OCCURRENCE identity carrier: which
-- module declared the interface this predicate names.  Stripped by every
-- renderer (`ir/sexp.mdk`, `tools/printer.mdk`, `tools/doc.mdk`, `ppConstraint`
-- in `types/typecheck.mdk`) exactly the way `ELoc` is, so dumps and printed
-- source are byte-identical to the pre-#1110 tree.
--
-- `constraintLoc` spans the interface name as written, `None` for a constraint a
-- tool synthesises; renderers strip it too.
--
-- Named-field record, and the constraint PREFIX is LOAD-BEARING — the
-- field-namespace rule stated in full on `Ty.TyCon` above.  A bare `head`/`args`
-- would collide across records, which is the emitter wrong-slot hazard that rule
-- exists for.  (It would NOT also make this type's patterns match a `Require`:
-- since #1217/#1462 a record pattern matches by CONSTRUCTOR first — see the
-- `Decl` comment below.)  Positional was
-- not an option: a positional widening re-churns every pattern site again at the
-- next field, whereas a partial record pattern tolerates added fields for free.
public export data Constraint = Constraint {
  constraintHead : String,
  constraintArgs : List Ty,
  constraintOrigin : TyConOrigin,
  constraintLoc : Option Loc,
}

-- Build a `Constraint` whose interface identity has NOT been acquired yet
-- (#1110).  The peer of `tyConUnresolved`, same contract: the ONE producer of an
-- occurrence-layer `OriginUnresolved` for this node, so
-- `grep -rw constraintUnresolved` is the exact worklist PR C drains when resolve
-- starts stamping interface occurrences.
--
-- 🚨 NOT for REBUILDING an existing constraint — use record UPDATE
-- (`Constraint { c | constraintArgs = … }`).  Re-synthesising from projected
-- fields silently resets an acquired identity, and the stamper's immunity rule
-- (fill in only a still-unresolved origin) makes that reset permanent.
export
constraintUnresolved : String -> List Ty -> Option Loc -> Constraint
constraintUnresolved iface args loc = Constraint {
  constraintHead = iface,
  constraintArgs = args,
  constraintOrigin = OriginUnresolved,
  constraintLoc = loc,
}

-- ── Declared type-parameter kinds (EFFECTS-SEMANTICS §6.1) ────────────────
-- The SURFACE spelling of a kind, as written on a declaration head:
-- `data Async (e : Effect) a`, `interface I (f : Effect -> Type -> Type)`.
-- `KindArrow` is right-associated by the parser; parentheses survive only as
-- left-nesting (`(Type -> Type) -> Type`), never as redundant structure, so
-- the printer can re-derive the source spelling from the tree alone.
--
-- Deliberately NOT the typechecker's `Kind` (`KType`/`KRow`, `types/`): this
-- is a parsed artefact that must round-trip through `fmt` byte-for-byte, and
-- it exists before any kind inference has run.  The two meet where the
-- typechecker RESOLVES a parameter's kind, not in the AST.
public export data KindAnn =
  | KindType
  | KindEffect
  -- `Authority L`: a parameter in the declared domain of the effect label
  -- `L`.  The label's declaring origin is stamped by resolve exactly as an
  -- `EffAtomTy`'s is; the parser leaves it unresolved.
  -- The span is the label's, so a diagnostic about it (an unknown label, a
  -- label with no domain to draw authorities from) points at it.
  -- The flag is the `*` of `Authority L*`: the parameter ranges over the
  -- domain's patterns only, so an extension of a value within it stays
  -- within it.
  | KindAuthority String TyConOrigin Bool (Option Loc)
  | KindArrow KindAnn KindAnn

-- The kind as the parser produces it: the label's origin is resolve's to
-- stamp, so before resolve it carries none.
export
kindAuthorityUnstamped : String -> Bool -> Option Loc -> KindAnn
kindAuthorityUnstamped l pat loc = KindAuthority l OriginUnresolved pat loc

-- The `*` a pattern-ranging binder writes after its label.
export
patternMark : Bool -> String
patternMark True = "*"
patternMark False = ""

-- The SOURCE spelling of a kind, and of a whole declaration head's parameter
-- list.  It lives HERE, beside the node, for the reason `firstTyLoc` below
-- does: three separate tools render a declaration head — `tools/printer` (and
-- through it `fmt`, where dropping an annotation would DELETE a kind from the
-- user's source), `tools/doc`, and `tools/lsp` — and a second hand-rolled copy
-- is how two spellings drift apart.
export
kindAnnSource : KindAnn -> String
kindAnnSource KindType = "Type"
kindAnnSource KindEffect = "Effect"
kindAnnSource (KindAuthority l _ pat _) = "Authority \{l}\{patternMark pat}"
kindAnnSource (KindArrow a b) = "\{kindAnnArg a} -> \{kindAnnSource b}"

-- The source spelling of a qualifier's terms, `@p` or the joined `@(a | "b/*")`,
-- shared by every tool that renders a `TyQual` for the reason
-- `kindAnnSource` is.
export
qualifierSource : (String -> String) -> List EffParamTy -> String
-- `@` takes a name, a string or a parenthesised term.
qualifierSource esc [EPSet xs] = "@(" ++ authTermsSurface esc [EPSet xs] ++ ")"
qualifierSource esc ps = "@" ++ authTermsSurface esc ps

-- The names an atom's written parameter refers to: the parameter itself, or
-- the axes of a product.
export
effParamNames : EffParamTy -> List String
effParamNames (EPName n) = [n]
effParamNames (EPProduct axes) = flatMap (a => effParamNames (snd a)) axes
effParamNames (EPTop | EPLit _ | EPSet _ | EPIn _ _ _) = []

-- The names a written authority term refers to.
export
authTermNames : List EffParamTy -> List String
authTermNames ps =
  flatMap
    (p => match p
      EPName n => [n]
      _ => [])
    ps

-- The labels a written qualifier reads a literal under.
export
qualTermLabels : List EffParamTy -> List String
qualTermLabels ps =
  flatMap
    (p => match p
      EPIn l _ _ => [l]
      _ => [])
    ps

-- A labelled literal as the parameter its label's own atom would write: the
-- form the domain's readers take.
export
unlabelledTerm : EffParamTy -> EffParamTy
unlabelledTerm (EPIn _ _ s) = EPLit s
unlabelledTerm p = p

-- The arrow associates right, so only a LEFT operand that is itself an arrow
-- needs parentheses: `Effect -> Type -> Type` prints bare, and `(Type ->
-- Type) -> Type` keeps exactly the one pair that carries meaning.
kindAnnArg : KindAnn -> String
kindAnnArg (k@(KindArrow _ _)) = "(\{kindAnnSource k})"
kindAnnArg k = kindAnnSource k

-- One head parameter as it was written: `a`, or `(e : Effect)`.
export
tyParamSource : String -> Option KindAnn -> String
tyParamSource p None = p
tyParamSource p (Some k) = "(\{p} : \{kindAnnSource k})"

-- A head's whole parameter list.  A SHORT kind list (a decl synthesised
-- without one) degrades to bare names rather than truncating the parameters.
export
tyParamSources : List String -> List (Option KindAnn) -> List String
tyParamSources [] _ = []
tyParamSources (p :: ps) (k :: ks) = tyParamSource p k :: tyParamSources ps ks
tyParamSources (p :: ps) [] = p :: tyParamSources ps []

-- ── Loc plumbing (issue 480) ──────────────────────────────────────────────
-- These live HERE, beside `Loc`/`Ty`, because they are diagnostic-quality
-- infrastructure every stage needs: `resolve` locates a duplicate signature,
-- `typecheck` locates an effect/kind/coherence error, all from the same
-- judgment.  They must not fork into module-private copies of the `Ty` walk
-- (such as `firstTyLoc` in resolve, or a typecheck-private walk) or
-- of the combinator (`orElseLoc`), which is exactly how the
-- next one gets written slightly differently.  `rule-duplicate-body` cannot
-- see that class: its floor is 10 nodes and these bodies are smaller.
--
-- ⚠️ The `Expr` walkers are deliberately NOT here.  There are five of them
-- (`exprLoc` in types/typecheck.mdk AND a differently-behaved `exprLoc` in
-- frontend/desugar.mdk, `firstExprLoc` in frontend/ast_walk.mdk,
-- `clauseBodyLoc` in frontend/exhaust.mdk, `implBodyLoc` in
-- types/typecheck.mdk) and they are five DIFFERENT judgments — shallow vs
-- app-head-descending vs deep pre-order vs guard-arm-descending vs
-- let-chain-only.  Unifying them would move diagnostic locations tree-wide.

-- the first `Some` loc, else the second (so a captured record-site span wins,
-- and a `None` capture still degrades to the live fallback).
export
orElseLoc : Option Loc -> Option Loc -> Option Loc
orElseLoc (Some l) _ = Some l
orElseLoc None fallback = fallback

-- The type node [ty] with the span of each atom of the row it writes given by
-- [f].  A node that writes no row is itself.
export
mapRowAtomLocs : (EffAtomTy -> Option Loc) -> Ty -> Ty
mapRowAtomLocs f (TyEffect atoms tails t) =
  TyEffect (map (atom => { atom | eatLoc = f atom }) atoms) tails t
mapRowAtomLocs f (TyRow atoms tails l) =
  TyRow (map (atom => { atom | eatLoc = f atom }) atoms) tails l
mapRowAtomLocs _ (t@(TyCon {} | TyVar _ | TyApp _ _ | TyFun _ _ | TyTuple _ | TyAuth _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyConstrained _ _)) =
  t

-- [ty] with each part that has no span of its own located at [loc], at any
-- depth: a constructor, a row, an authority, a qualifier and an effect atom.
-- The parts of an alias's expansion are placed with it where the alias is
-- used, and the use's arguments keep their own.
export
locateTyAt : Option Loc -> Ty -> Ty
locateTyAt None ty = ty
locateTyAt loc ty =
  let fill own = orElseLoc own loc
  let located t = mapRowAtomLocs (atom => fill atom.eatLoc) (tyWithLoc fill t)
  fst (mapTyFull (t => (located t, True)) ty)

-- The type node [ty] with its own span given by [f], where it holds one.
export
tyWithLoc : (Option Loc -> Option Loc) -> Ty -> Ty
tyWithLoc f (t@(TyCon { tyConLoc = loc })) = TyCon { t | tyConLoc = f loc }
tyWithLoc f (TyRow atoms tails loc) = TyRow atoms tails (f loc)
tyWithLoc f (TyAuth p loc) = TyAuth p (f loc)
tyWithLoc f (TyQual t names loc) = TyQual t names (f loc)
tyWithLoc _ (t@(TyVar _ | TyApp _ _ | TyFun _ _ | TyTuple _ | TyEffect _ _ _ | TyNamed _ _ _ | TyConstrained _ _)) =
  t

-- Whether a written constraint takes a dictionary parameter: every predicate does, over
-- type variables, over a row alone or over neither, so that the binder's own given
-- answers the goal it states (DICT-SEMANTICS §3).  A constraint with no argument is not
-- a predicate.
export
constraintTakesSlot : Constraint -> Bool
constraintTakesSlot c = not (isEmpty c.constraintArgs)

-- The constraints a method type writes in its own context, in declaration order: one
-- dictionary parameter each.
export
methodLevelConstraints : Ty -> List Constraint
methodLevelConstraints (TyConstrained cs t) =
  filter constraintTakesSlot cs ++ methodLevelConstraints t
methodLevelConstraints (TyEffect _ _ t) = methodLevelConstraints t
methodLevelConstraints _ = []

-- First `Loc` in a PRE-ORDER walk of a `Ty`, keep-first, `None` if the type
-- carries none.  Only `TyCon` and `TyRow` carry a span of their own; `TyVar`
-- has none (that residual gap is why a fully-parametric `impl Foo a` head
-- still falls back to the file-start caret), so a type built only from type
-- variables yields `None`.  A row over such a type gives the span of its
-- first atom: `<FileRead p> a` is placed at `FileRead`.
export
firstTyLoc : Ty -> Option Loc
firstTyLoc (TyCon { tyConLoc = loc }) = loc
firstTyLoc (TyVar _) = None
firstTyLoc (TyApp f x) = orElseLoc (firstTyLoc f) (firstTyLoc x)
firstTyLoc (TyFun f x) = orElseLoc (firstTyLoc f) (firstTyLoc x)
firstTyLoc (TyTuple ts) = firstTyLocList ts
firstTyLoc (TyEffect atoms _ t) =
  orElseLoc (firstTyLoc t) (firstTyLocBy (atom => atom.eatLoc) atoms)
firstTyLoc (TyNamed _ t _) = firstTyLoc t
firstTyLoc (TyQual t _ l) = orElseLoc (firstTyLoc t) l
firstTyLoc (TyConstrained _ t) = firstTyLoc t
firstTyLoc (TyRow _ _ l) = l
firstTyLoc (TyAuth _ l) = l

-- The same walk across a LIST of types, left to right — an impl head's args
-- (`impl Iface Ty1 Ty2…`), a tuple's elements, a method's signature parts.
export
firstTyLocList : List Ty -> Option Loc
firstTyLocList = firstTyLocBy firstTyLoc

-- The first span [f] finds in [xs], left to right.
firstTyLocBy : (a -> Option Loc) -> List a -> Option Loc
firstTyLocBy _ [] = None
firstTyLocBy f (x :: rest) = orElseLoc (f x) (firstTyLocBy f rest)

-- a resolved typeclass-dispatch route (filled by the typed-pipeline typechecker).
-- RNone = no route.  On a method occurrence with no interface word it is a
--   standalone, or an ambiguous re-exported method whose return type is a variable
--   (#4131); eval leaves that value for arg-tag dispatch.  Anywhere else it is a hole
--   the completeness judgment rejects (T-UNROUTED-DISPATCH);
-- RKey = the selected instance's canonical impl key (`core::Ord|Float|`; a bare
--   head tag names no instance and is a hole) plus its own requires routes
--   recursively (Phase 83/84 #5: the nested element-dict routes so dict_of_route
--   builds a structured VDict carrying every element dict the impl body needs),
--   then one route per DIRECT superinterface of the dictionary's interface, in
--   declaration order, each solved at the same goal (DICT-SEMANTICS §2: a
--   dictionary carries its supers);
-- RDict = read the named dict parameter at runtime (enclosing constraint);
-- RDictFwd = like RDict but for return-position sites: also forward the structured
--   dict's own requires into the selected impl body (Phase 83/84 #5).
-- RProj = the dictionary a route denotes, projected along a path of direct-super
--   indices (DICT-SEMANTICS §3 super).  A dictionary stores its supers before its
--   requires, so an index names the same slot whichever instance the dictionary is.
--   An index past the supers names a `requires` dictionary, which only a projection
--   of a dictionary whose instance is known may use (an inherited default's body
--   specialized to its instance, `core_ir_lower.specializeRow`).
-- RScalar = NOT a typeclass dispatch route.  It is the SCALAR-TYPE TAG typecheck
-- stamps on an EBinOp whose operand GROUNDS to a concrete primitive, so lowering
-- can carry that type into CBinPrim's tag field and the native emitter picks the
-- scalar instruction without re-deriving the operand LTy structurally — the
-- emitter's LTInt is its default-for-unrecoverable, so an `icmp` keyed on LTy
-- alone would compare boxed String/Float POINTERS as integers.  An ARITHMETIC
-- operand is stamped with its own primitive head, including `RScalar "Int"`,
-- `RScalar "Float"`, and the fixed-width integer tags (resolveArithSite;
-- SHARED-FLOAT-RESIDUAL-DESIGN §3(C)). Comparisons retain their solved primitive
-- head through stampOpRouteVal: Int, Float, String, Bool, Char, U64, or I64.
-- Tagged fixed-width operands use Int; boxed64 operands retain their signedness.
-- Operands that stay polymorphic retain the structural or dictionary path.
-- A route is a graph: equal `RKey`s are one node, told by the `RouteId` that
-- `frontend/route.mdk` gives them.  Only that module builds an `RKey` or a `RouteId`,
-- and a reader that descends into a route goes through it, since the graph read as a
-- tree is exponential in its depth.
public export data Route =
  | RNone
  | RKey RouteId String (List Route) (List Route)
  | RDict String
  | RDictFwd String
  | RScalar String
  | RProj Route (List Int)

public export data RouteId = RouteId String

-- The fixed-width integer heads (`docs/design/INTEGER-TYPES-DESIGN.md` §2).  Each
-- shares `Int`'s tagged word and holds a value in `0 .. 2^n - 1`; the static type
-- is the only difference.  An arithmetic `RScalar` carrying one of these names is
-- what tells every engine to reduce the result modulo 2^n.
-- `fixedWidthMask` is the one list of them: the value mask (`2^n - 1`) of each
-- head, `None` for every other name.
export
fixedWidthMask : String -> Option Int
fixedWidthMask "U8" = Some 255
fixedWidthMask "U16" = Some 65535
fixedWidthMask "U32" = Some 4294967295
fixedWidthMask _ = None

export
isFixedWidthHead : String -> Bool
isFixedWidthHead h = isSome (fixedWidthMask h)

-- A literal's value negated, for the parser's and typechecker's `-N` forms.  The
-- lexer spells the magnitude 2^62 as `intMinBound` (it has no positive `Int`), and
-- `-2^62` is that same value, so it negates to itself; `Int` negation of it traps.
export
negateLiteral : Int -> Int
negateLiteral n = if n == intMinBound then n else 0 - n

-- `U64` (`docs/design/INTEGER-TYPES-DESIGN.md` §6.2) is NOT a fixed-width head in
-- the sense above: a 64-bit value does not fit `Int`'s tagged word, so it is a boxed
-- cell on every engine, and nothing that `fixedWidthMask` licenses (mask after the
-- `Int` op, word compare, in-range literal as a plain `LInt`) holds for it.  Its
-- arithmetic is still a builtin, stamped `RScalar "U64"`.
export
isU64Head : String -> Bool
isU64Head h = h == "U64"

-- Every builtin unsigned head: an arithmetic or comparison operand grounded to one
-- is lowered as a builtin rather than dispatched through its `Num`/`Ord` impl.
export
isUnsignedHead : String -> Bool
isUnsignedHead h = isFixedWidthHead h || isU64Head h

-- The signed heads (INTEGER-TYPES-DESIGN §2).  `I32` shares `Int`'s tagged word
-- and holds its value sign-extended, so the word compare is its order and an
-- in-range literal is its word; an arithmetic result is sign-extended from bit 31.
-- `I64` is a boxed cell like `U64`, with a header of its own.
export
isI32Head : String -> Bool
isI32Head h = h == "I32"

export
isI64Head : String -> Bool
isI64Head h = h == "I64"

-- The heads whose value is a 64-bit cell rather than `Int`'s word.
export
isBoxed64Head : String -> Bool
isBoxed64Head h = isU64Head h || isI64Head h

-- The heads that share `Int`'s tagged word: a comparison is the word compare and a
-- literal pattern is a constant compare on the word.
export
isTaggedFixedHead : String -> Bool
isTaggedFixedHead h = isFixedWidthHead h || isI32Head h

-- Every builtin fixed-width integer head, unsigned or signed: an arithmetic or
-- comparison operand grounded to one is lowered as a builtin rather than
-- dispatched through its `Num`/`Ord` impl.
export
isFixedIntHead : String -> Bool
isFixedIntHead h = isUnsignedHead h || isI32Head h || isI64Head h

-- The value range of a tagged fixed-width head, for the literal range check.
export
taggedFixedRange : String -> Option (Int, Int)
taggedFixedRange "I32" = Some (-2147483648, 2147483647)
taggedFixedRange h = map (mask => (0, mask)) (fixedWidthMask h)

-- The diagnostic for a positive 2^62 where an `Int` is wanted.  The parser raises
-- it for a pattern and the typechecker for an expression (where 2^62 is a wide
-- literal refused at `Int`); `driver/diagnostics.mdk` attaches the help to the
-- parser's by this message.  One wording, so the two stages cannot drift.
export
intMinLiteralMsg : String
intMinLiteralMsg = "integer literal too large for Int (max 4611686018427387903)"

export
intMinLiteralHelp : String
intMinLiteralHelp =
  "`Int` is 63-bit, spanning [-4611686018427387904, 4611686018427387903]; 4611686018427387904 fits only as the negative -4611686018427387904, so write it with its `-`"

-- ── evidence identity ──────────────────────────────────────────────
-- A site and the goal that solves it are associated BY VALUE: the marked node
-- carries an `EvId`, the typechecker keeps the cell the solver writes through under
-- that id (`mintMethodCell`, `mintSite` in `types/typecheck.mdk`), and a reader looks
-- the solved route up by id in the published table.  `compiler/eval/eval.mdk` cannot
-- import a typechecker-private cell, and a table it can read is the only shape that
-- crosses that boundary.
--
-- The `String` is the module the site was recorded in, the `Int` its ordinal within
-- the graph run.  UNIQUENESS RESTS ON THE ORDINAL ALONE, not on the pair: `freshEvId`
-- draws it from a graph-global monotone counter that `graphLineageRun` deliberately
-- carries across resets, and the published table (`types/route_key.mdk`) indexes its
-- array by that ordinal less the table's lowest one, never consulting the module
-- half.  The module half is a TRIPWIRE: it is what lets that lookup panic instead of
-- answering when an entry comes back stamped by a module the node did not ask for.
--
-- The tripwire cannot fire for today's readers (`evSiteRouteIn`, `evSiteLitIn`,
-- `evSiteHeadIn`, `evMethodRoutesIn` and `evDictRoutesIn` in `types/route_key.mdk`),
-- because each reads with the id its own node carries, the very id `freshEvId`
-- stamped into the goal, so the comparison is a tautology at every live site.  It is
-- still not dead weight, and a reader must not conclude from
-- the ordinals' present uniqueness that the module half can be dropped: a memo layer
-- that swapped a whole cell rather than rewinding it, or any change that made
-- ordinals per-module, resurrects a stale or colliding ordinal — and a per-module
-- scheme would destroy uniqueness silently, which is the case the module half is
-- there to turn into a panic.
public export data EvId = EvId String Int

-- The id of a site no mark pass has visited.  The parser, desugar and every node
-- built after inference carry it; the typechecker's mark pass replaces it with a
-- minted id.  It is recognised by its negative ordinal alone (`isUnminted`).
export
unminted : EvId
unminted = EvId "" (0 - 1)

export
isUnminted : EvId -> Bool
isUnminted (EvId _ n) = n < 0

-- The trailing field of an operator node: the operator's own token, and its evidence
-- site.  The token names the operator to a tool and starts the span a check of a unary
-- operator reports; a binary operator's span is its operands'.  A node desugaring makes for some other notation (the `++` of an
-- interpolated string) carries `noDeclLoc`, the operator of a section its own token.
public export data OpPlace = OpPlace Loc EvId

-- An operator the source does not write, not yet marked.
export
unwrittenOp : OpPlace
unwrittenOp = OpPlace noDeclLoc unminted

-- ── binder identity ───────────────────────────────────────────────────────────
-- The key under which the typechecker publishes what a source binder holds at run
-- time (`compiler/types/runtime_types.mdk`).  A binder's `Loc` cannot be that key:
-- its file field is always empty, lambda, do-bind and guard parameters carry the
-- zero span, and desugar mints many binders at one site, so two binders of
-- different types share a `Loc` routinely.
--
-- Same shape and same discipline as `EvId`: the `String` is the module the binder
-- was minted for (`""` where the minting call had none to give, which includes the
-- whole prelude), the `Int` an ordinal from one process-global monotone counter,
-- and uniqueness rests on the ordinal alone.  The module half is a tripwire the
-- table compares on every hit.
--
-- Every binder node carries one: `PVar`, `PAs`, a record-pattern field (whose id
-- names a binder only when the field is a pun), a `LetBind`, each `DFunDef`
-- clause, and each property parameter.  The parser and every synthesizing pass
-- build them with `noBinderId`; `stampBinderIds` (`compiler/frontend/desugar.mdk`)
-- mints the real ones as the last step of desugar, and every later pass that
-- rebuilds a binder carries its id across unchanged.
public export data BinderId = BinderId String Int deriving (Eq, Debug)

-- What a stamped variable occurrence names: a local binder by its `BinderId`, or a
-- top-level binder of the module being checked by its `Ident`.
-- lint-disable-next-line rule-clone-type
public export data NameRef = Local BinderId | Global Ident deriving (Eq, Debug)

-- The id of a binder no minting pass has visited.  Its ordinal is negative, so no
-- table row can ever answer it.
export
noBinderId : BinderId
noBinderId = BinderId "" (0 - 1)

-- The evidence shapes.  `EvOne` and `EvMany` are one per destination arm a goal
-- can have: a single site route, or a dictionary application's slot-ordered route
-- list.  `EvMethod` is published PER METHOD OCCURRENCE, not per goal: an
-- `EMethodAt` node's interface identity (the `ifaceWordOf` word of the
-- interface whose method the occurrence resolved to — `""` when the occurrence
-- denotes no interface method, such as a standalone shadow), its selected
-- denotation pre-use arrow arity and three route answers (its dispatch route,
-- the selected impl's `requires` dicts, and the method's own `=>` dicts) in the
-- order the solver's `EvCell` refs hold them
-- (`ecIface`/`ecArity`/`ecTag`/`ecImpl`/`ecMeth`, `compiler/types/typecheck.mdk`).
-- The identity is what lets every engine keep two interfaces' same-spelled
-- methods apart at one dispatch tag (#1265, #1619): the route alone names a
-- type, never an interface.  The node
-- itself carries no route: its two cells are the method name and the `EvId`
-- that addresses that cell, and a reader reaches the routes by
-- looking the id up (`evMethodRoutesIn`, `compiler/types/route_key.mdk`).  One node
-- can be the destination of zero goals (the
-- unbound-method recovery arm writes a final route without pushing one) or three
-- (the return-site and arg-stamp goals both stamp `ecTag`), so the node,
-- not the goal, is the unit the reader looks up.
-- The arity distinction is the point, so `Result` cannot stand in for it: these
-- are evidence SHAPES, not a success and a failure, and an empty `EvMany` (a
-- dictionary application with no slots) is a legitimate solution rather than an
-- error.  `EvOne`/`EvMany` mirror `EvDest`, whose arms they answer.
-- The site arms are published one per site node, under the id the node carries: an
-- operator site's route is an `EvOne`, a numeric literal's default float and
-- `fromInt` route are an `EvLit`, and a field access's or record update's resolved
-- record head is an `EvHead`.
-- lint-disable-next-line rule-clone-type
public export data EvVal =
  | EvOne Route
  | EvMany (List Route)
  | EvMethod String Int Route (List Route) (List Route)
  | EvLit (Option Float) Route
  | EvHead String

public export data EvEntry = EvEntry EvId EvVal

-- The published solution: a SPINE of entries, not a keyed structure.  This module
-- sits below every reader, so a map type here would put that map's instances into
-- the dispatch scope of the entire compiler; a reader that looks entries up by id
-- builds its own index once instead.
export type EvTable = List EvEntry

-- a resolved lexical address for a variable reference (STAGE2-DESIGN §2.0, the
-- de-risked first half: resolve EMITS the slot; eval does NOT yet consume it —
-- the tree-walker keeps its by-name frame scan).  ALocal frame slot mirrors the
-- runtime env's frame list, `List (List (String, Ref Value))`, exactly: `frame`
-- is how many frames down the stack the binder sits (0 = innermost), `slot` is
-- its index within that frame (the order matchPat binds names).  AGlobal = not
-- lexically bound (top-level / prelude / extern) — eval resolves it by name, so
-- the slot would not help; the address still records that resolve looked.
public export data Addr = ALocal Int Int | AGlobal

public export data Pat =
  | PVar String Loc BinderId
  | PWild
  | PLit Lit
  | PCon String TyConOrigin (List Pat)
  | PCons Pat Pat
  | PTuple (List Pat)
  | PList (List Pat)
  | PAs String Loc BinderId Pat
  -- alternatives, left to right: at least two, none of them itself a POr.
  -- Every alternative binds the same names; binders and bound names read the
  -- first alternative.
  | POr (List Pat)
  | PRng Lit Lit Bool
  | PRec String TyConOrigin (List RecPatField) Bool
  -- `(p : T)` in a binding LHS (a lambda parameter, a do-bind or guard-bind
  -- pattern): matches what [p] matches, and the value has the written type.
  -- The parser builds it (`exprToPat`) so the printer and the tools keep the
  -- written type; desugar turns it into an expression
  -- annotation on the bound value, so no pass from resolve on sees one.
  | PAnn Pat Ty
  -- Where the source writes the pattern under it: the head's name for a `PCon` or a
  -- `PRec`, the whole pattern for any other.  The parser puts one on every pattern
  -- but a `PVar`, a `PAs` (each has its own name's place) and a `PAnn` (its pattern
  -- has one); a pattern a pass builds has none.  It is transparent, as `ELoc` is to an
  -- expression, and is dropped where a pattern enters Core IR (`eraseBytePat`).
  | PLoc Loc Pat

-- one field of a record pattern: `field` (pun, None) or `field = pat`
-- The Loc is the field-name token (#913 Inc 2b: a punned field `{x}` binds
-- `x`, and rename must land on the field token, not the enclosing match Loc).
-- The `BinderId` names the binder a pun introduces; a field with a subpattern
-- binds nothing itself and keeps `noBinderId`.
public export data RecPatField = RecPatField String Loc BinderId (Option Pat)

public export data Guard = GBool Expr | GBind Pat Expr

-- match arm: pattern, guard qualifiers, body
public export data Arm = Arm Pat (List Guard) Expr

-- statements in a bare block (EBlock) or monadic do-block (EDo)
public export data DoStmt =
  | DoExpr Expr
  | DoBind Pat Expr
  -- DoLet <mut> <rec> pat rhs. NOTE: the `mut` Bool is ALWAYS False — `let mut`
  -- is rejected at the parser (`letKind TMut = failP letMutRemovedMsg`, beta
  -- immutability model), so no `mut`-flag logic remains anywhere downstream.
  -- The field is retained (vs. dropped) only to avoid an ~87-site arity churn
  -- across every pass + the s-expr round-trip.  The Loc is the `let` keyword's
  -- span, where a pattern that fails to match is reported.  No printer or dump
  -- renders it, and a synthesized statement carries `noDeclLoc`.
  | DoLet Bool Bool Pat Expr Loc
  | DoAssign String Expr

-- parts of an interpolated string `"…\{expr}…"`
-- lint-disable-next-line rule-clone-type
public export data InterpPart = InterpStr String | InterpExpr Expr

-- a function/where guard arm: `| guards = body`
public export data GuardArm = GuardArm (List Guard) Expr

-- a record field assignment: `field = expr`
public export data FieldAssign = FieldAssign String Expr

-- an operator section: `(op)` / `(op e)` / `(e op _)`.  The Loc is the operator's token
-- (`OpPlace`).
public export data Section =
  | SecBare String Loc
  | SecRight String Expr Loc
  | SecLeft Expr String Loc

-- one clause of a `where`/let-group binding: parameter patterns + body
public export data FunClause = FunClause (List Pat) Expr

-- a `where`/let-group binding: a name with one or more (coalesced) clauses.
-- The Loc is the first clause's name token, where a call whose clauses and
-- guards all fall through is reported.  Like `DFunDef`'s site it is never
-- rendered, and a synthesized binding carries `noDeclLoc`.
public export data LetBind = LetBind String (List FunClause) Loc BinderId

public export data Expr =
  | ELit Lit
  | EVar String
  | EApp Expr Expr
  | ELam (List Pat) Expr
  -- ELet <site> <rec> pat rhs body.  The site is the `let` keyword's span,
  -- where a pattern that fails to match is reported; a synthesized `let`
  -- carries `noDeclLoc`.  It is a field rather than an `ELoc` around the node
  -- because the typechecker reads every `ELoc` as the span of the expression
  -- it wraps.  No printer or dump renders it.
  | ELet Loc Bool Pat Expr Expr
  | EMatch Expr (List Arm)
  | EIf Expr Expr Expr
  -- A binary operator.  The `EvId` of its place names the operator's site: the parser
  -- and every node built after inference carry `unminted`, and the typechecker's
  -- mark pass mints it.  The route the solver decides for the site is published
  -- under that id and read back with `evSiteRouteIn` (`types/route_key.mdk`).  A
  -- comparison, equality or arithmetic operator whose operand grounds to a
  -- non-primitive type gets a dispatch route, and dictPass rewrites the node into
  -- the method application (==→eq, /=→not(eq …), <→lt, +→add, …); a primitive
  -- operand gets `RNone` or a scalar tag, and the node stays the builtin operator.
  -- An `unminted` site answers `RNone`.  sexp/astdump ignore the place.
  | EBinOp String Expr Expr OpPlace
  -- A unary operator.  The `EvId` of its place names the operator's site, minted as
  -- for `EBinOp`.  For `-` (Num's `negate`) whose operand grounds to a non-primitive
  -- Num type the solver publishes a dispatch route under that id, and dictPass
  -- rewrites the node into `EMethodAt "negate"`; a primitive operand answers `RNone`
  -- or a scalar tag and the node stays the builtin operator.  `!` never routes
  -- (`unopMethod "!"` = None).  sexp/astdump ignore the place.
  | EUnOp String Expr OpPlace
  | EInfix String Expr Expr
  -- field access `r.f`.  The trailing `EvId` names the access's site: the parser
  -- carries `unminted` and the typechecker's mark pass mints it.  Inference
  -- publishes the resolved record head under that id (`evSiteHeadIn`,
  -- `types/route_key.mdk`); "" means unknown, and an `unminted` site answers "".
  -- The emitter reads the head to pick the record by (recHead, label), so two
  -- records sharing a field name at different indices resolve to the correct
  -- offset.  The head is the record's owner-qualified name, derived at the stamp
  -- from the declaring module the selected record carries in its own result type
  -- (`stampedRecordHead` in `types/typecheck.mdk`), so its cross-module identity
  -- does not depend on the mangler having run before elaboration.  sexp and the
  -- printer ignore the id.
  | EFieldAccess Expr String EvId
  | ETuple (List Expr)
  | EListLit (List Expr)
  | EArrayLit (List Expr)
  | ERangeList Expr Expr Bool
  | ERangeArray Expr Expr Bool
  -- index/slice sugar.  `a.[i]` is `EIndex`; `a.[lo..hi]` / `a.[lo..=hi]` is
  -- `ESlice`, whose trailing `Bool` is the inclusive flag.  `rewriteSugar`
  -- (`frontend/desugar.mdk`) rewrites both to `index` / `slice` method calls, so
  -- no stage after desugar expects either node.
  | ESlice Expr Expr Expr Bool
  | ELetGroup (List LetBind) Expr
  | ESection Section
  | EIndex Expr Expr
  | EAnnot Expr Ty
  -- Head-pinned type annotation (`e :~ T`).  The parser never produces this, but
  -- desugar's container-literal lowering does: `Map { … }`/`Set { … }` become
  -- `(fromEntries [...] :~ Name …)`, pinning the result type so `fromEntries`
  -- dispatches by the literal's named type.
  | EHeadAnnot Expr Ty
  | EBlock (List DoStmt)
  -- Monadic block.  The Bool is the DEFERRED flag: False for a `do` block
  -- (desugars to `andThen`/`pure`), True for a `defer` block (desugars to
  -- `deferThen`/`deferPure`, the graded Deferred* family).  Both share every
  -- statement form, continuation shape, and layout rule.
  | EDo Bool (List DoStmt)
  | EStringInterp (List InterpPart)
  | EGuards (List GuardArm)
  | ERecordCreate String TyConOrigin (List FieldAssign)
  -- functional record update `{ base | f = v … }`.  The trailing `EvId` names
  -- the site whose published head is the resolved record head of the receiver
  -- (stamped by inferRecordUpdate; "" = unknown), owner-qualified and read exactly
  -- as EFieldAccess carries it, for the same reason: two records sharing a field
  -- name at different slot indices are indistinguishable from the field label
  -- alone, so an emitter that guesses the record from the first update label
  -- writes the wrong slot.  sexp and the printer ignore the id.
  | ERecordUpdate Expr (List FieldAssign) EvId
  | EVariantUpdate String TyConOrigin Expr (List FieldAssign)
  | EMapLit String (List (Expr, Expr))
  | ESetLit String (List Expr)
  -- `x@subpat` in a binding LHS (lambda/do-bind param): the parser emits EAsPat,
  -- which exprToPat lowers to PAs.  Elsewhere resolve would reject it, so it
  -- never survives into a typed program (the reference's `EAsPat`).
  | EAsPat String Expr
  -- `(e1 | e2 | ...)` in a binding LHS; exprToPat lowers it to POr.  Produced
  -- only inside parentheses, so a bare `|` stays a guard.
  | EOrPat (List Expr)
  -- Method_marker output (the parser never produces these; the typecheck-filled
  -- ref the reference carries is irrelevant pre-typecheck, so just the name).
  | EMethodRef String
  | EDictApp String
  -- A variable reference annotated with its resolved lexical address (STAGE2-
  -- DESIGN §2.0).  The parser never produces this — it emits plain `EVar`; the
  -- self-hosted resolve's `annotateProgram` pass rewrites `EVar n` → `EVarAt n
  -- addr`, carrying the (frame, slot) the eventual slot-indexing eval will read.
  -- The name is kept for the AGlobal by-name fallback and method/shadow lookup.
  -- Unconsumed today (no eval arm, no sexp/astdump clause), so every dump stays
  -- byte-identical: this node only ever lives in resolve's annotated output.
  | EVarAt String Addr
  -- Resolve-only: a variable or constructor occurrence stamped by resolve's
  -- `stampExpr` walk with the binder it names: `Local` the BinderId of a local
  -- binder, `Global` the identity of the declaration the module's scope binds the
  -- spelling to, in the namespace the spelling names (a top-level binder of the
  -- module being checked, an import, a prelude or runtime-catalog name, a
  -- qualified `A.n`, an own interface method, a constructor), core's own names
  -- included.  A name the scope binds to none or to two declarations stays a
  -- plain `EVar`, which only a module resolve rejected keeps.
  -- Transparent: sexp/printer render as bare `n`, lower/mangle strip it to
  -- `EVar n`.  Only ever lives in the transient tree typecheck infers.
  | ERef String NameRef
  -- Method occurrence (return-position `pure`/`empty`/… or arg-position dispatch)
  -- rewritten by the self-hosted typecheck's pre-pass:
  -- the method name, the `NameRef` of the `ERef` it marks (a method the module's scope
  -- binds is `Global`; a local abstraction's rename keeps its binder's `Local`), and
  -- the identity under which the solver publishes this occurrence's answer (`EvMethod`,
  -- read through `evMethodRoutesIn` in `compiler/types/route_key.mdk`).  Only appears
  -- in the typed eval pipeline, never in parse/mark output.
  --
  -- The published answer has three parts, in this order.  The dispatch route:
  -- RKey = the concrete impl's head type — or, when two impls share that head type
  -- (TYPECHECK-AUDIT C7), the canonical impl key (`iface|args|name`); eval narrows the
  -- VMulti by matching EITHER against each candidate's head tag or its key.  RDict =
  -- the enclosing constrained function's dict parameter (read at runtime, then
  -- narrow).
  --
  -- The second part carries the SELECTED impl's `requires` dicts (the reference's
  -- res_impl_dicts): when the route resolves to a parametric impl with a `requires`
  -- (e.g. `impl Default (List a) requires Default a`), each constraint becomes one
  -- route, eval folds them onto the narrowed impl value as leading args so the
  -- element dict reaches a return-position ref inside the impl body (`def` in
  -- `def = [def]`).  Empty for every ordinary site (no requires) — eval's fold is a
  -- no-op then.  Single-level only (`def : List Int`); nested dicts are residual #5.
  --
  -- The THIRD part carries the method's OWN method-level-constraint dicts (the
  -- reference's res_method_dicts): a method whose signature has a `=>` constraint
  -- over a tyvar that is NOT the interface param (the canonical case is
  -- `foldMap : Monoid m => (a -> m) -> t a -> m`, where `Monoid m` constrains the
  -- result monoid `m`, independent of the container `t`).  At a call site the
  -- constraint's concrete type → one RKey route; eval folds them onto the method
  -- value as leading args BEFORE the impl-requires dicts, matching the params
  -- dict_pass prepends to the method's default body / impl clauses, so a
  -- return-position ref inside that body (`empty` in foldMap's default) reads the
  -- caller-supplied dict.  Empty for every ordinary site — eval's fold is a no-op.
  | EMethodAt String NameRef EvId
  -- Constrained-function occurrence (`f` where `f : C a => …`) rewritten by the
  -- same pre-pass: the function name + the `NameRef` of the `ERef` it marks + the
  -- identity under which the solver publishes this occurrence's routes, one per `=>`
  -- constraint.  Eval applies the matching dictionaries as leading args, lining up
  -- with the dict params
  -- dict_pass prepended to f's definition; it resolves the id through the table
  -- `elaborateModules` publishes (`evDictRoutesIn`,
  -- `compiler/types/route_key.mdk`) rather than through a cell, because the
  -- interpreter cannot reach a typechecker-private ref.
  | EDictAt String NameRef EvId
  -- Transparent source-location wrapper.  The parser wraps atom/leaf and statement-form productions
  -- (matching parser.mly's atoms + let/if/match/function/do/lambda/as-pat) so
  -- typecheck/resolve can attribute errors to a precise expression span: the
  -- typechecker scopes the span of the innermost enclosing construct as a value
  -- (`ModuleCtx.mcLoc`), never a cell.  Semantically transparent: every stage either recurses
  -- through it or strips it.  sexp.mdk renders it transparently and core_ir_
  -- lower.mdk strips it before Core IR, keeping only the trap sites of the
  -- nodes that can abort (`Loc` above), so the parse and sexp gates stay
  -- byte-identical.  The parser never builds nested binop/app wrappers (it
  -- wraps leaves + statement forms only, exactly like parser.mly).
  | ELoc Loc Expr
  -- Phase 150: transparent marker wrapping a do-lowered andThen/pure chain;
  -- carries the do-block's loc so typecheck can emit a tailored "do requires a
  -- monad" error.  Desugar-introduced, never parsed/round-tripped.
  | EDoOrigin Loc Expr
  -- A source integer literal in expression position, polymorphic over `Num a`.
  -- The parser emits this, never `ELit (LInt)`, for an integer in expression
  -- position; a pattern-position literal stays `PLit (LInt)`.  The second field
  -- names the literal's site, minted like an operator's: `unminted` until the
  -- typechecker's mark pass mints it.  The solver publishes two answers under that
  -- id, read back with `evSiteLitIn`: the float the literal defaulted to, if its type
  -- grounded to Float, and the `fromInt` route.  dictPass rewrites the node to
  -- `ELit (LFloat f)` for a float, `ELit (LInt n)` for an unrouted literal, or
  -- `EApp (EMethodAt "fromInt" ...) (ELit (LInt n))` when the literal stays a
  -- polymorphic `Num a` and must dispatch through the enclosing dictionary.
  -- Eval and emit never see an `ENumLit`; an `unminted` site answers `(None, RNone)`.
  -- sexp/astdump render it as `(ELit (LInt n))`.
  --
  -- The last field is the original source lexeme, carried verbatim from the `TInt`
  -- token so `fmt` can reproduce the author's radix and separators: `0xD800` stays
  -- `0xD800`, `1_000` keeps its underscore.  A negative fused literal stores the
  -- sign in the lexeme.  Empty means synthesized (desugar, `exprToPat`) and the
  -- printer falls back to `intToString`.  No other stage reads it.
  | ENumLit Int EvId String
  -- An integer literal above 2^62, which `LInt` cannot hold: the value's high and
  -- low 32-bit halves, an operator site holding the `fromInt` route, and the source
  -- lexeme.  The lexer mints it for a magnitude in `2^62 .. 2^64 - 1`; the
  -- typechecker accepts it only where the literal's type grounds to `U64` or `I64`
  -- (`checkWideLiterals`) and rewrites it to `ELit (LU64 hi lo)` or
  -- `ELit (LI64 hi lo)`, so eval and emit never see it.
  | EWideLit Int Int EvId String

-- import paths: `import q.{members}`, `import q.path`, `import q.*`, `import q as A`
--
-- IMPORT ALIASING — every import binds (ORIGIN name, LOCAL name) pairs.  The origin
-- is the name in the EXPORTING module; the local is the name it lands under HERE.
-- Without an alias the two coincide, which is why every consumer historically used a
-- single bare name.  Two surface forms introduce a divergence:
--
--   `import m.{a as b}`  member alias  → origin `a`, local `b`
--   `import m as A`      module alias  → origin `f`, local `A.f`, for every value
--                                        `f` that `m` exports
--
-- An alias REPLACES the unqualified import: `import m as A` does NOT also bind bare
-- `f`, and `import m.{a as b}` does NOT also bind `a`.  That is what makes a name
-- collision between two modules resolvable (the whole point of aliasing).
--
-- A module alias's local names are DOTTED (`A.f`).  That is deliberate: a dot cannot
-- occur in a surface identifier, so `A.f` can never collide with a user name, and it
-- reads correctly in a diagnostic ("Unbound variable: A.f").  It is only ever a SCOPE
-- KEY — `frontend/desugar.mdk` rewrites the qualified reference `A.f` (parsed as an
-- `EFieldAccess` on the alias) to a plain `EVar "A.f"`, and `types/private_mangle.mdk`
-- maps it back to the origin module's real symbol, so no dotted name ever reaches the
-- emitted code.
public export data UseMember = UseMember String Bool Loc (Option String)
public export data UsePath =
  | UseName (List String)
  | UseGroup (List String) (List UseMember)
  | UseWild (List String)
  | UseAlias (List String) String

-- the name a UseGroup member has in the EXPORTING module (what to look up).
export
useMemberOrigin : UseMember -> String
useMemberOrigin (UseMember n _ _ _) = n

-- the member's alias, if it was written `a as b`.
export
useMemberAlias : UseMember -> Option String
useMemberAlias (UseMember _ _ _ alias) = alias

-- the source span of a UseGroup member.
export
useMemberLoc : UseMember -> Loc
useMemberLoc (UseMember _ _ loc _) = loc

-- the name a UseGroup member binds HERE: its alias if it has one, else its own name.
export
useMemberLocal : UseMember -> String
useMemberLocal (UseMember n _ _ alias) = optionOr n alias

-- the local name a MODULE alias binds an origin export under: `A` + `f` → `A.f`.
export
qualifiedLocal : String -> String -> String
qualifiedLocal alias n = "\{alias}.\{n}"

-- The module alias desugar reaches the prelude through for the names it
-- generates.  `$` cannot start a surface identifier, so no user binding can
-- spell, shadow or collide with it.
export
preludeAlias : String
preludeAlias = "$core"

export
guardMissName : String
guardMissName = "$guard$miss"

-- The pattern of the arm taken when an `if let` (parser) or a guard's bind (desugar)
-- misses.  The pattern tried may be irrefutable, and no one wrote the arm, so the
-- redundancy check never reports it.
export
guardMiss : Pat
guardMiss = PVar guardMissName (Loc "" 0 0 0 0) noBinderId

-- `name` as desugar spells a generated reference to the prelude's declaration.
export
preludeQualified : String -> String
preludeQualified n = qualifiedLocal preludeAlias n

-- Whether [spelling] is the generated reference to the prelude's [name]: the
-- alias-qualified spelling, or the bare one inside the prelude itself.
export
isPreludeSpelling : String -> String -> Bool
isPreludeSpelling name spelling =
  spelling == name || spelling == preludeQualified name

-- a property-test parameter `(name : ty)`.
-- The Loc is the param-NAME token (#913 Inc 2b: renaming a prop param must
-- land on its own token, not the prop's name string).  The BinderId is
-- `noBinderId` until `stampBinderIds` mints it, as for `PVar`.
public export data PropParam = PropParam String Loc BinderId Ty

-- interface / impl pieces
-- an interface default: one `FunClause` per source clause line, in source order
public export data MethodDefault = MethodDefault (List FunClause)
-- The 4th field is the METHOD NAME's own source span (#1499 / D2-L2): a
-- declaration-site diagnostic about an interface method (e.g.
-- `W-PRELUDE-METHOD-SHADOW`) must land on the name token, and no `Decl`
-- constructor and no `Ty` carries a loc.  `None` where the node is synthesized
-- rather than parsed.
public export data IfaceMethod =
  IfaceMethod String Ty (Option MethodDefault) (Option Loc)
-- `interface Sub … : Sup a` — a SUPERINTERFACE occurrence.  `superOrigin` is the
-- #1110 interface-occurrence identity of `Sup`; `superParams` are the subject
-- interface's own type-parameter NAMES the superinterface is applied to (not
-- `Ty`s), which is why this node has no `Ty` position at all.  Prefixed fields,
-- stripped by every renderer — same contract as `Constraint` above.  `superLoc`
-- spans the interface name as written.
public export data Super = Super {
  superHead : String,
  superParams : List String,
  superOrigin : TyConOrigin,
  superLoc : Option Loc,
}

-- `impl I (T a) requires Eq a` — one `requires` predicate.  Structurally a
-- `Constraint` at a different syntactic site, and kept as its own type because
-- the two print differently (`=>` vs `requires`) and the tree already separates
-- them.  `requireOrigin`: #1110 interface-occurrence identity.  `requireLoc`
-- spans the interface name as written, `None` for a derived impl's context.
public export data Require = Require {
  requireHead : String,
  requireArgs : List Ty,
  requireOrigin : TyConOrigin,
  requireLoc : Option Loc,
}

-- The `constraintUnresolved` peers.  See its comment for the full contract; the
-- short version is: these are the ONLY producers of an unresolved occurrence
-- identity for their node, and a REBUILD must use record update instead.
export
superUnresolved : String -> List String -> Option Loc -> Super
superUnresolved iface params loc = Super {
  superHead = iface,
  superParams = params,
  superOrigin = OriginUnresolved,
  superLoc = loc,
}

export
requireUnresolved : String -> List Ty -> Option Loc -> Require
requireUnresolved iface args loc = Require {
  requireHead = iface,
  requireArgs = args,
  requireOrigin = OriginUnresolved,
  requireLoc = loc,
}
public export data ImplMethod = ImplMethod String (List Pat) Expr

-- data/record declarations
public export data DataVis = VisPrivate | VisAbstract | VisPublic
public export data Field = Field String Ty
-- `ConNamed fields nameOmitted`: named-field (record-style) constructor
-- payload.  nameOmitted is a pure surface marker — True when the ctor name
-- was omitted in the source short form `data X = { … }` (the synthesized ctor
-- name equals the tycon name).  It changes nothing downstream (typecheck / eval
-- / emit / deriving all use the stored name); only the printer/fmt consults it
-- to round-trip the short form back as `data X = { … }`.
public export data ConPayload = ConPos (List Ty) | ConNamed (List Field) Bool
public export data Variant = Variant String ConPayload

-- declaration attributes: `@deprecated "msg"` (`None` for a bare `@deprecated`),
-- `@inline`, `@must_use`, `@noinline` (the native backend keeps the function a
-- separate symbol)
public export data Attr =
  | AttrDeprecated (Option String)
  | AttrInline
  | AttrMustUse
  | AttrNoInline

-- What wrote an impl.  [WrittenImpl]: an `impl` block, at the span of the interface name in
-- it.  [DerivedImpl]: a `deriving` clause, at the span of the name in that clause.  A span
-- is absent on a parse that records none and for an impl a tool synthesises.
-- Two ways to declare an impl, neither a failure of the other.
-- lint-disable-next-line rule-clone-type
public export data ImplSource =
  | WrittenImpl (Option Loc)
  | DerivedImpl (Option Loc)
  deriving (Eq)

-- The span of the interface name an `impl` block writes; a derived impl has none.
export
implIfaceLoc : ImplSource -> Option Loc
implIfaceLoc (WrittenImpl loc) = loc
implIfaceLoc (DerivedImpl _) = None

-- One name inside a `deriving (…)` clause, carrying the span of the NAME itself
-- so desugar can point a "cannot derive" diagnostic at the offending name rather
-- than at the decl.  The loc is `Some` only on the `parseLocated` path (the same
-- convention as `TyCon`'s `Option Loc`); the pure `parse` path leaves placeholders.
public export data DeriveRef = DeriveRef String (Option Loc)

export
deriveRefName : DeriveRef -> String
deriveRefName (DeriveRef n _) = n

-- One `extern name : ty` declaration.  `edLoc` spans the name through the end of
-- the type.  `edBinds` lists the per-host bind clauses; plain data, so a
-- module interface can serialize it as a field.
public export data ExternDecl = ExternDecl {
  edPub : Bool,
  edName : String,
  edTy : Ty,
  edLoc : Loc,
  edBinds : List ExternBind,
}

-- One `bind <host> "<symbol>"` clause of an extern declaration.
public export data ExternBind = ExternBind {
  ebHost : String,
  ebSymbol : String,
  ebLoc : Loc,
}

-- The field names of each record constructor, in declared order.  The interpreter
-- and both backends lay a record out by this table and no other: the declaration is
-- always there, whatever dead-code removal keeps and whichever record sites a walk
-- would see, and it gives create, access, update and pattern one order.
export
declaredRecordFieldOrders : List Decl -> List (String, List String)
declaredRecordFieldOrders decls = flatMap recordFieldOrders decls

recordFieldOrders : Decl -> List (String, List String)
recordFieldOrders (DData { dataCtors = variants }) =
  flatMap variantFieldOrder variants
recordFieldOrders (DAttrib _ d) = recordFieldOrders d
recordFieldOrders _ = []

export
variantFieldOrder : Variant -> List (String, List String)
variantFieldOrder (Variant n (ConNamed fs _)) = [(n, map fieldName fs)]
variantFieldOrder _ = []

export
externDecls : List Decl -> List ExternDecl
externDecls [] = []
externDecls ((DExtern d) :: rest) = d :: externDecls rest
externDecls ((DAttrib _ d) :: rest) = externDecls (d :: rest)
externDecls (_ :: rest) = externDecls rest

-- The host bindings an extern declares: its bind clauses as written, or,
-- with none, a `c` binding under its Medaka name.  A `js` binding is never
-- implied.  The declaration rules, the target walls and both emitters read an
-- extern's bindings through this function and nowhere else.
export
externBindings : ExternDecl -> List ExternBind
externBindings d = match d.edBinds
  [] => [ExternBind { ebHost = "c", ebSymbol = d.edName, ebLoc = d.edLoc }]
  bs => bs

-- The symbol an FFI row binds for `host`.  Each emitter reads its own host's
-- binding through this, so the two backends cannot disagree on which clause
-- a declaration's call goes to.
export
hostSymbol : String -> List (String, String) -> Option String
hostSymbol _ [] = None
hostSymbol host ((h, sym) :: rest)
  | h == host = Some sym
  | otherwise = hostSymbol host rest

-- The rows with a binding for `host`, each carrying that binding's symbol.  A
-- declaration with no binding for `host` has no row, so it reaches no import
-- or `declare` of that host.
export
hostRows : String ->
  List (String, (List (String, String), a)) ->
  List (String, (String, a))
hostRows _ [] = []
hostRows host ((n, (binds, sig)) :: rest) = match hostSymbol host binds
  Some sym => (n, (sym, sig)) :: hostRows host rest
  None => hostRows host rest

public export data Decl =
  -- pub? name type site.  The site is the name token, where a signature with
  -- no binding or a second signature for one name is reported.  No printer or
  -- dump renders it.
  | DTypeSig Bool String Ty Loc
  | DExtern ExternDecl
  -- pub? name params body site id.  One clause; a multi-clause function is a run
  -- of same-named DFunDefs, each with its own `BinderId`.  The site is the clause's name token, so a call
  -- whose clauses and guards all fall through is reported at the function's
  -- first clause.  No printer or dump renders it, it takes no part in clause
  -- grouping, and a synthesized clause carries `noDeclLoc`.
  | DFunDef Bool String (List Pat) Expr Loc BinderId
  -- ── the four TYPE-DECLARATION forms carry module identity (#1110) ────────
  -- `DData`/`DNewtype`/`DTypeAlias`/`DInterface` each gained a `…Origin` field,
  -- stamped by resolve (`stampGraphTyOrigins`, `frontend/resolve.mdk`) with the
  -- module the declaration was written in.
  --
  -- ⚠️ THESE FIELDS ARE READ, AND THE WORK THIS COMMENT LISTED AS FUTURE HAS
  -- LANDED.  It said "NOTHING READS IT YET — this PR is deliberately
  -- byte-identical", true when #1110 Stage A-1 wrote it and false since Stage
  -- A-2: `DData.dataOrigin` reaches `registerVariants o` (`types/typecheck.mdk`),
  -- so the dispatch GOAL side now DOES acquire identity from the declaration;
  -- `DInterface.ifaceOrigin` is the write side of A-2.4's interface-namespace key
  -- (`ifaceTabKey o name`, reached from `registerData` / `classEnvRowsOf` /
  -- `methodRowsInto` / `ownMethodIdent`) and of `lowerDeclImpl`'s
  -- default-method identity (`ir/core_ir_lower.mdk`).  Derive the readers rather
  -- than reading a list here:
  --
  --     grep -rn --include=*.mdk 'dataOrigin|ifaceOrigin|newtypeOrigin|tyAliasOrigin' \
  --       compiler/types compiler/ir compiler/tools
  --
  -- ⚠️ FOUND BY GREPPING FOR THE OTHER SPELLINGS OF A CLAIM CORRECTED
  -- ELSEWHERE (found in review), and that is the whole lesson: a "nothing
  -- reads this" sentence is a NEGATIVE ABOUT THE WHOLE TREE, it expires the moment
  -- any unit adds a reader, and no gate notices.  `types/typecheck.mdk`'s `Mono`
  -- comment and `frontend/resolve.mdk`'s stamper comment carried the same sentence
  -- about different fields and each had to be corrected separately.
  --
  -- 🚨 The three positional forms became NAMED-FIELD RECORDS in the same step,
  -- and the two halves are not separable: a positional widening re-churns every
  -- one of the ~130 pattern sites again at the next field, whereas a PARTIAL
  -- record pattern (`DData { dataName = n }`) already tolerates fields added
  -- later.  `DInterface` was already a record and shows the payoff — it
  -- needed edits at exactly its two TOTAL construction sites and nowhere else.
  --
  -- 🚨 FIELD NAMES ARE PREFIXED BECAUSE THEY ARE A PROGRAM-GLOBAL NAMESPACE.
  -- Two records sharing a field name at DIFFERENT INDICES make the native
  -- emitter read the wrong slot — `run` stays correct while the BUILT binary is
  -- wrong (#1216: a bare `loc` on `Ty.TyCon` vs `Finding`'s, which only
  -- `diff_compiler_lint_cache` caught).  Every name introduced here was checked
  -- for global uniqueness across `compiler/`, `stdlib/` and `sqlite/`; see the
  -- PR body for the command.  `DInterface`'s pre-existing BARE `pub`/`def`/
  -- `name`/`typarams`/`supers`/`methods` are the grandfathered exposure #1216
  -- tracks — the new `ifaceOrigin` is prefixed rather than joining them.
  --
  -- ✅ AS OF `S-record-pattern-identity` (#1217/#1462), A RECORD PATTERN MATCHES BY
  -- CONSTRUCTOR, LIKE ANY OTHER PATTERN — `matchPat`'s `VRecord` arm in
  -- `compiler/eval/eval.mdk` now binds and compares the constructor, mirroring the
  -- `VCon` arm below it:
  --
  --     matchPat (PRec ctor fields _) (VRecord ctor2 recFields)
  --       | ctor == ctor2 = matchRecFields fields recFields
  --       | otherwise = None
  --
  -- So `{ }` and `{ ... }` are no longer universal catch-alls across sibling
  -- constructors — `DInterface { methods }` (or `DInterface {}`, or `DInterface
  -- { ... }`) now matches ONLY a `DInterface` value; a `DImpl` value falls through
  -- to a later arm as expected, and `run`/native agree at exit 0 (previously `run`
  -- picked the first arm sharing any label while the built binary picked the
  -- right constructor — see the fix's report, §6.3, for the measured divergence
  -- table).
  --
  -- ⚠️ THE OLD RULE — "name at least one label no sibling constructor has" — is
  -- still good DEFENSIVE STYLE, not because matching is unsound without it, but
  -- because it keeps a pattern legible and keeps `desugarPat _ (PRec _ _ True) =
  -- PWild`'s SEPARATE exhaustiveness defect (also #1217, also fixed in the same
  -- carrier) from mattering: a record arm that already names a discriminating
  -- label reads unambiguously regardless of how `...` desugars. Prefer it where
  -- convenient; it is no longer required for correctness.
  --
  -- ⚠️ Exhaustiveness is a WARNING here, exit 0 — a missed arm does not fail the
  -- build, it fails at RUNTIME.  Audit arms as a SET.
  --
  -- The four `…ParamKinds`/`typaramKinds` fields below are the DECLARED kinds
  -- of the head's type parameters (EFFECTS-SEMANTICS §6.1).  Each is
  -- POSITIONAL and the same length as the sibling name list, carrying `None`
  -- wherever the head wrote a bare parameter — partial annotation (§6.3) is
  -- the common case, so a `Some` in one slot says nothing about the others.
  | DData {
    dataVis : DataVis,
    dataName : String,
    dataParams : List String,
    dataParamKinds : List (Option KindAnn),
    dataCtors : List Variant,
    dataCtorBinders : List (List (String, KindAnn)),
    dataDerives : List DeriveRef,
    dataOrigin : TyConOrigin,
    dataExtern : Bool,
    dataNameLoc : Option Loc,
    dataCtorLocs : List (Option Loc),
  }
  -- the span of the type's name, `None` for a declaration a tool synthesises
  -- declared `extern data`: no constructors, values produced only by
  -- externs (an opaque FFI resource such as a socket)
  -- Each constructor's EXISTENTIAL binders (EFFECTS-SEMANTICS §4.1), written
  -- as kinded parameters leading its fields: `AnyHandle (p : Authority
  -- FileRead) (Handle p)`.  Positional with `dataCtors`, the same length,
  -- `[]` for a constructor that binds none, on the same footing as the
  -- head's `dataParamKinds` beside `dataParams`.
  -- `dataCtorLocs` spans each constructor's name, positional with `dataCtors`
  -- too; `[]` for a declaration a tool synthesises, and `None` for a constructor
  -- whose name the source omits (`data X = { … }`).
  | DUse Bool UsePath Loc
  -- pub? name domain? axes origin.  `effect Foo` (atomic host capability),
  -- `effect Net Prefix` (domain-carrying), `effect Fetch Product (Host :
  -- Prefix, Method : Set)` (a Product's declared axis schema, in declaration
  -- order: the first axis is the PRIMARY one a bare string literal lifts
  -- into; empty for every other domain).  The origin is the declaration's own
  -- identity, stamped by resolve exactly like `dataOrigin`; an occurrence of
  -- the label carries the same identity on its `EffAtomTy`.  The span is the
  -- declaration's, so a diagnostic about its domain or axes points at it;
  -- `None` for a declaration a tool synthesises.
  | DEffect Bool String (Option String) (List (String, String)) TyConOrigin (Option Loc)
  -- pub? name params keyword body, and pub? name keyword body: the span is the
  -- `prop` or `test` keyword's, which is where a report places the declaration.
  | DProp Bool String (List PropParam) Loc Expr
  | DTest Bool String Loc Expr
  | DInterface {
    pub : Bool,
    def : Bool,
    name : String,
    typarams : List String,
    typaramKinds : List (Option KindAnn),
    supers : List Super,
    methods : List IfaceMethod,
    ifaceOrigin : TyConOrigin,
    ifaceNameLoc : Option Loc,
  }
  -- #1110 decl-layer identity.  Prefixed; the six above are the
  -- grandfathered bare names #1216 tracks, not a precedent to follow.
  --
  -- ⚠️ `implOrigin` is an OCCURRENCE carrier, not a decl-layer one: an `impl` is
  -- not a declaration of the interface it names, it is a USE of one — which is
  -- why the retired origin-agreement carrier census deliberately
  -- has no `DImpl` arm and must not grow one.  It is the identity of `iface`,
  -- the peer of `Constraint`/`Require`/`Super` above.  The identity of the
  -- TYPE(s) being implemented is already carried by the `Ty`s in `tys`.
  --
  -- Free side benefit worth knowing: `implOrigin` is the first label on this
  -- constructor that `DInterface` does not also have, so it is now available as
  -- the unique discriminator the `Decl` comment above asks every record arm to
  -- name.  Retrofitting the existing shared-label arms is #1217's business, not
  -- this carrier's — but new arms have no excuse.
  | DImpl {
    pub : Bool,
    iface : String,
    tys : List Ty,
    reqs : List Require,
    methods : List ImplMethod,
    implOrigin : TyConOrigin,
    implSource : ImplSource,
  }
  -- `tyAliasRhs` is the expansion; `tyAliasOrigin` is #1110 decl identity.
  | DTypeAlias {
    tyAliasPub : Bool,
    tyAliasName : String,
    tyAliasParams : List String,
    tyAliasParamKinds : List (Option KindAnn),
    tyAliasRhs : Ty,
    tyAliasOrigin : TyConOrigin,
    tyAliasNameLoc : Option Loc,
  }
  -- `newtypeName` is the TYPE name, `newtypeCtor` the (single) constructor's;
  -- `newtypeOrigin` is #1110 decl identity.
  | DNewtype {
    newtypePub : Bool,
    newtypeName : String,
    newtypeParams : List String,
    newtypeParamKinds : List (Option KindAnn),
    newtypeCtor : String,
    newtypeCtorBinders : List (String, KindAnn),
    newtypeFieldTy : Ty,
    newtypeDerives : List DeriveRef,
    newtypeOrigin : TyConOrigin,
    newtypeNameLoc : Option Loc,
  }
  -- the constructor's existential binders, as `dataCtorBinders`
  -- top-level `let rec … with …` mutually-recursive group
  | DLetGroup Bool (List LetBind)
  -- `@attr…` annotations wrapping the next decl.  Source trees hold the wrapper
  -- over any declaration, so a pass that reads one matches on `bareDecl d`.
  -- Desugar takes it off (`unwrapAttributes`): from resolve on it stands only
  -- over a `DTypeSig` or a `DFunDef`, and only for `@noinline`.
  | DAttrib (List Attr) Decl

-- The declaration under any attributes.  An attribute is metadata: the wrapped
-- declaration declares what the bare one does.
export
bareDecl : Decl -> Decl
bareDecl (DAttrib _ d) = bareDecl d
bareDecl d = d

-- Every attribute over a declaration, outermost first.
export
declAttrs : Decl -> List Attr
declAttrs (DAttrib attrs d) = attrs ++ declAttrs d
declAttrs _ = []

-- [extra] appended to the decls of the LAST of [mods], the entry: the loader
-- returns modules dependency-first.  The position, not a recomputed module id,
-- because a key recomputed from the target path and roots can differ from the
-- loader's (a target below its own `medaka.toml`), which would inject into the
-- wrong module or none.
export
injectIntoLast : List Decl ->
  List (String, List Decl) ->
  List (String, List Decl)
injectIntoLast _ [] = []
injectIntoLast extra [(mid, decls)] = [(mid, decls ++ extra)]
injectIntoLast extra (m :: rest) = m :: injectIntoLast extra rest

-- ── FRESH type declarations, identity not yet acquired (#1110) ──────────────
-- The peers of `tyConUnresolved` above, and the same contract: these are the
-- ONLY producers of a decl-layer `OriginUnresolved`, so `grep -rwE
-- 'dDataUnresolved|dTypeAliasUnresolved|dNewtypeUnresolved'` plus the parser's
-- one `ifaceOrigin = OriginUnresolved` literal is the exact worklist a later A-1
-- PR drains.  They exist so the parser (which has no module id — it has a token
-- stream) states the absence once, positionally, instead of every construction
-- site spelling out a record literal that would then re-churn at the next field.
--
-- 🚨 NOT for REBUILDING an existing decl.  A rebuild must use record UPDATE
-- (`DData { d | dataCtors = … }`), because passing an already-stamped decl's
-- fields through here would silently reset its origin to `OriginUnresolved` —
-- the identity-destroying shape #1219 found in `substTyVars`, and one the
-- immunity rule cannot repair (`stampDeclOrigin` re-stamps only what a driver
-- re-runs over, and the emit path runs it once).
export
dDataUnresolved : DataVis ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (List (String, KindAnn)) ->
  List DeriveRef ->
  Decl
dDataUnresolved vis n params kinds variants binders derives = DData {
  dataVis = vis,
  dataName = n,
  dataParams = params,
  dataParamKinds = kinds,
  dataCtors = variants,
  dataCtorBinders = binders,
  dataDerives = derives,
  dataOrigin = OriginUnresolved,
  dataExtern = False,
  dataNameLoc = None,
  dataCtorLocs = [],
}

-- `extern data Socket (h : Authority Net)`: a head with no constructors whose
-- values only externs produce, so the externs' signatures are its only proof
-- sources.  Its visibility is abstract when exported: there is nothing to
-- make public.
export
externDataUnresolved : Bool ->
  String ->
  List String ->
  List (Option KindAnn) ->
  Decl
externDataUnresolved pub n params kinds = DData {
  dataVis = if pub then VisAbstract else VisPrivate,
  dataName = n,
  dataParams = params,
  dataParamKinds = kinds,
  dataCtors = [],
  dataCtorBinders = [],
  dataDerives = [],
  dataOrigin = OriginUnresolved,
  dataExtern = True,
  dataNameLoc = None,
  dataCtorLocs = [],
}

export
dTypeAliasUnresolved : Bool ->
  String ->
  List String ->
  List (Option KindAnn) ->
  Ty ->
  Decl
dTypeAliasUnresolved pub n params kinds rhs = DTypeAlias {
  tyAliasPub = pub,
  tyAliasName = n,
  tyAliasParams = params,
  tyAliasParamKinds = kinds,
  tyAliasRhs = rhs,
  tyAliasOrigin = OriginUnresolved,
  tyAliasNameLoc = None,
}

-- ⚠️ `DInterface` was ALREADY a record, so unlike its three siblings this helper
-- buys no churn saving — it exists solely so the parser does not have to NAME
-- `OriginUnresolved`.  `test/typecheck_compiler_source.sh`'s §8 I6.3 ratchet pins
-- the set of files allowed to name that constructor to three (this one, resolve's
-- stamper, and a probe that only patterns on it), and that ratchet is worth more
-- than the one line of directness it costs here.
export
dInterfaceUnresolved : Bool ->
  Bool ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List Super ->
  List IfaceMethod ->
  Decl
dInterfaceUnresolved pub isDefault n typarams kinds supers methods = DInterface {
  pub = pub,
  def = isDefault,
  name = n,
  typarams = typarams,
  typaramKinds = kinds,
  supers = supers,
  methods = methods,
  ifaceOrigin = OriginUnresolved,
  ifaceNameLoc = None,
}

-- ⚠️ `DImpl` mints an OCCURRENCE carrier, not a decl-layer one (see its comment
-- above), so this helper belongs to the `constraintUnresolved` family and NOT to
-- the `d*Unresolved` decl-layer producer ratchet — the two are pinned separately
-- in `test/typecheck_compiler_source.sh`.  Like `dInterfaceUnresolved` it buys no
-- churn saving (`DImpl` was already a record); it exists so the parser and
-- desugar do not have to NAME `OriginUnresolved`, which is what keeps that
-- constructor's file set pinned at three.
export
dImplUnresolved : Bool ->
  String ->
  List Ty ->
  List Require ->
  List ImplMethod ->
  Decl
dImplUnresolved pub iface tys reqs methods = DImpl {
  pub = pub,
  iface = iface,
  tys = tys,
  reqs = reqs,
  methods = methods,
  implOrigin = OriginUnresolved,
  implSource = WrittenImpl None,
}

export
dNewtypeUnresolved : Bool ->
  String ->
  List String ->
  List (Option KindAnn) ->
  String ->
  List (String, KindAnn) ->
  Ty ->
  List DeriveRef ->
  Decl
dNewtypeUnresolved pub n params kinds con binders fty derives = DNewtype {
  newtypePub = pub,
  newtypeName = n,
  newtypeParams = params,
  newtypeParamKinds = kinds,
  newtypeCtor = con,
  newtypeCtorBinders = binders,
  newtypeFieldTy = fty,
  newtypeDerives = derives,
  newtypeOrigin = OriginUnresolved,
  newtypeNameLoc = None,
}

-- The span of a type or interface declaration's name, set by the parser.
export
setDeclNameLoc : Loc -> Decl -> Decl
setDeclNameLoc l (d@(DData { dataName = _ })) =
  DData { d | dataNameLoc = Some l }
setDeclNameLoc l (d@(DNewtype { newtypeName = _ })) =
  DNewtype { d | newtypeNameLoc = Some l }
setDeclNameLoc l (d@(DTypeAlias { tyAliasName = _ })) =
  DTypeAlias { d | tyAliasNameLoc = Some l }
setDeclNameLoc l (d@(DInterface { ifaceOrigin = _ })) =
  DInterface { d | ifaceNameLoc = Some l }
-- An `impl`'s "name" is the interface it names: the span of that token.
setDeclNameLoc l (d@(DImpl { implOrigin = _ })) =
  DImpl { d | implSource = WrittenImpl (Some l) }
setDeclNameLoc _ d = d

-- The spans of a `data` declaration's constructor names, set by the parser.
export
setDataCtorLocs : List (Option Loc) -> Decl -> Decl
setDataCtorLocs locs (d@(DData { dataName = _ })) =
  DData { d | dataCtorLocs = locs }
setDataCtorLocs _ d = d

-- The span of a declaration's name where the declaration records one.
export
declNameLoc : Decl -> Option Loc
declNameLoc (DData { dataNameLoc = l }) = l
declNameLoc (DNewtype { newtypeNameLoc = l }) = l
declNameLoc (DTypeAlias { tyAliasNameLoc = l }) = l
declNameLoc (DInterface { ifaceNameLoc = l }) = l
declNameLoc (DEffect _ _ _ _ _ l) = l
declNameLoc (DAttrib _ d) = declNameLoc d
declNameLoc _ = None

-- ── generic Ty/Decl/Expr traversal (#1110) ──────────────────────────────────
-- A TOTAL, change-flagged rewrite of every `Ty` position in a decl or an expr.
-- It lives HERE, beside the nodes it walks, for the same reason `firstTyLoc`
-- does: it is infrastructure more than one stage needs, and a second hand-rolled
-- copy is how the two drift.  Two consumers today:
--
--   * `tools/codemod.mdk` — the `medaka codemod` source-rewriting framework, its
--     original home (moved here by #1110, unchanged apart from the `ERef` arm
--     noted below).
--   * `frontend/resolve.mdk` — the #1110 type-constructor origin stamper, which
--     cannot import `tools/` at all (a frontend stage importing a tool would
--     invert the layering and drag `parser`/`fmt` into every consumer's closure).
--
-- ⚠️ Keep the `Expr` arms in lockstep with `Expr` itself.  A new constructor makes
-- `mapTyInExpr` non-exhaustive — but be precise about what that is worth, because
-- the comment this replaces was wrong and the one it replaces in `mapTyInExpr`
-- below was wrong in the same way: a non-exhaustive match here is a WARNING, exit
-- 0.  Verified on this binary, not assumed: `non-exhaustive match of 'T'. Missing
-- case: 'C'` prints, and the very next line is `ok (2 declaration(s) checked, 0
-- errors)`.  So the walk does NOT fail the build on a missed node; it fails at
-- RUNTIME, when a tree containing one reaches it.  Adding the arm is on you.

-- `mapTyFull f t` applies `f` to EVERY Ty node in `t`, post-order (children
-- first, then the rebuilt node), OR-folding the change flags.  Effect rows nest,
-- so recursing the carried type of a `TyEffect` BEFORE applying `f` at that node
-- is what lets a transform see an already-rewritten inner row.
export
mapTyFull : (Ty -> (Ty, Bool)) -> Ty -> (Ty, Bool)
mapTyFull f ty =
  let (ty1, c1) = mapTyKids f ty
  let (ty2, c2) = f ty1
  (ty2, c1 || c2)

mapTyKids : (Ty -> (Ty, Bool)) -> Ty -> (Ty, Bool)
mapTyKids _ (t@(TyCon { tyConName = _ })) = (t, False)
mapTyKids _ (TyVar n) = (TyVar n, False)
mapTyKids f (TyApp a b) =
  let (a2, ca) = mapTyFull f a
  let (b2, cb) = mapTyFull f b
  (TyApp a2 b2, ca || cb)
mapTyKids f (TyFun a b) =
  let (a2, ca) = mapTyFull f a
  let (b2, cb) = mapTyFull f b
  (TyFun a2 b2, ca || cb)
mapTyKids f (TyTuple ts) =
  let (ts2, c) = mapTyListB f ts
  (TyTuple ts2, c)
mapTyKids f (TyEffect es tail t) =
  let (t2, c) = mapTyFull f t
  (TyEffect es tail t2, c)
-- A bare row atom (#997) has no wrapped Ty child to recurse into — a leaf,
-- like `TyCon`/`TyVar` above.  `mapTyFull`'s outer `f ty1` call still
-- visits the node itself.
mapTyKids _ (TyRow es tail l) = (TyRow es tail l, False)
mapTyKids _ (TyAuth p l) = (TyAuth p l, False)
mapTyKids f (TyNamed n t d) =
  let (t2, c) = mapTyFull f t
  (TyNamed n t2 d, c)
mapTyKids f (TyQual t ns l) =
  let (t2, c) = mapTyFull f t
  (TyQual t2 ns l, c)
mapTyKids f (TyConstrained cs t) =
  let (cs2, cc) = mapConstraintsB f cs
  let (t2, ct) = mapTyFull f t
  (TyConstrained cs2 t2, cc || ct)

mapTyListB : (Ty -> (Ty, Bool)) -> List Ty -> (List Ty, Bool)
mapTyListB _ [] = ([], False)
mapTyListB f (t :: ts) =
  let (t2, c1) = mapTyFull f t
  let (ts2, c2) = mapTyListB f ts
  (t2 :: ts2, c1 || c2)

mapConstraintsB : (Ty -> (Ty, Bool)) ->
  List Constraint ->
  (List Constraint, Bool)
mapConstraintsB _ [] = ([], False)
-- #1110: record UPDATE, so an acquired occurrence identity survives the rewrite.
mapConstraintsB f ((c@(Constraint { constraintArgs = tys })) :: rest) =
  let (tys2, c1) = mapTyListB f tys
  let (rest2, c2) = mapConstraintsB f rest
  (Constraint { c | constraintArgs = tys2 } :: rest2, c1 || c2)

-- ── generic Decl traversal ───────────────────────────────────────────────────
-- Threads `f` through EVERY Ty position of a decl (verified against ast.mdk):
-- signatures, externs, `data` variant payloads, prop params, interface method
-- sigs (+ their default bodies' Exprs), impl heads + requires (+ method Exprs),
-- type aliases, newtypes, let-groups, and `@attr`-wrapped decls.  `DEffect`
-- decls carry no Ty and are left untouched (the effect-labels codemod warns
-- about them separately).
export
mapTyInDecl : (Ty -> (Ty, Bool)) -> Decl -> (Decl, Bool)
mapTyInDecl f (DTypeSig pub n t site) =
  let (t2, c) = mapTyFull f t
  (DTypeSig pub n t2 site, c)
mapTyInDecl f (DExtern d) =
  let (t2, c) = mapTyFull f d.edTy
  (DExtern ({ d | edTy = t2 }), c)
mapTyInDecl f (DFunDef pub n ps e site bid) =
  let (e2, c) = mapTyInExpr f e
  (DFunDef pub n ps e2 site bid, c)
-- ⚠️ Record UPDATE, not re-construction: rebuilding from the projected fields
-- would DROP an already-acquired `dataOrigin`, which is exactly the identity-
-- destroying shape #1219 found in `substTyVars`.  Every rebuild arm below follows
-- the same rule.
mapTyInDecl f (d@(DData { dataCtors })) =
  let (vs2, c) = mapVariantsB f dataCtors
  (DData { d | dataCtors = vs2 }, c)
mapTyInDecl _ (DUse pub path loc) = (DUse pub path loc, False)
mapTyInDecl _ (DEffect pub n dom axes o l) = (DEffect pub n dom axes o l, False)
mapTyInDecl f (DProp pub n params loc body) =
  let (params2, c1) = mapPropParamsB f params
  let (body2, c2) = mapTyInExpr f body
  (DProp pub n params2 loc body2, c1 || c2)
mapTyInDecl f (DTest pub n loc body) =
  let (b2, c) = mapTyInExpr f body
  (DTest pub n loc b2, c)
-- ⚠️ PARTIAL record patterns, NO `...` rest marker.  This file's own `TyCon`
-- comment prefers it that way, and #1217 is the history: the
-- `desugarPat _ (PRec _ _ True) = PWild` arm USED TO collapse a `...` pattern to a
-- CATCH-ALL, so with it these two arms made the whole `Decl` match trivially
-- "exhaustive" and an unhandled constructor produced NO diagnostic at all
-- (measured then: `f (DA { da_x, ... })` silent where `g (DA { da_x })` correctly
-- reported `Missing case: 'DB _'`).  That arm was REMOVED by
-- `S-record-pattern-identity` (#1217/#1462); the one live lowering is
-- `desugarPat oracle (PRec name fields _)` in `frontend/exhaust.mdk`, which keeps
-- the constructor for the open form too.  These patterns arrived here with the
-- `...` in the move from `tools/codemod.mdk` and were fixed in place; a partial
-- pattern already tolerates fields added later, so the marker bought nothing
-- either way.
-- ✅ #1217's MATCHING half is fixed too: a record pattern is keyed on its
-- CONSTRUCTOR first and on its label set second, so an arm no longer HAS to name a
-- label no sibling has in order to reach the right value.  The `Decl` comment
-- above has the mechanism.
-- ⚠️ `ifaceOrigin = _` is kept as defensive style, but the reason this comment
-- gives for it is dead.  `methods` is a label `DImpl` also has, with its arm
-- BELOW — yet a `DImpl` value can no longer take this arm, because the match
-- compares the constructor.  Pre-existing (it arrived with the move from
-- `tools/codemod.mdk`); harmless to keep, not a requirement to replicate.
mapTyInDecl f (d@(DInterface { ifaceOrigin = _, methods })) =
  let (ms2, c) = mapIfaceMethodsB f methods
  (DInterface { d | methods = ms2 }, c)
mapTyInDecl f (d@(DImpl { tys, reqs, methods })) =
  let (tys2, c1) = mapTyListB f tys
  let (reqs2, c2) = mapRequiresB f reqs
  let (ms2, c3) = mapImplMethodsB f methods
  (DImpl { d | tys = tys2, reqs = reqs2, methods = ms2 }, c1 || c2 || c3)
mapTyInDecl f (d@(DTypeAlias { tyAliasRhs })) =
  let (t2, c) = mapTyFull f tyAliasRhs
  (DTypeAlias { d | tyAliasRhs = t2 }, c)
mapTyInDecl f (d@(DNewtype { newtypeFieldTy })) =
  let (t2, c) = mapTyFull f newtypeFieldTy
  (DNewtype { d | newtypeFieldTy = t2 }, c)
mapTyInDecl f (DLetGroup pub binds) =
  let (bs2, c) = mapLetBindsB f binds
  (DLetGroup pub bs2, c)
mapTyInDecl f (DAttrib attrs d) =
  let (d2, c) = mapTyInDecl f d
  (DAttrib attrs d2, c)

mapVariantsB : (Ty -> (Ty, Bool)) -> List Variant -> (List Variant, Bool)
mapVariantsB _ [] = ([], False)
mapVariantsB f (v :: vs) =
  let (v2, c1) = mapVariantB f v
  let (vs2, c2) = mapVariantsB f vs
  (v2 :: vs2, c1 || c2)

mapVariantB : (Ty -> (Ty, Bool)) -> Variant -> (Variant, Bool)
mapVariantB f (Variant n (ConPos tys)) =
  let (tys2, c) = mapTyListB f tys
  (Variant n (ConPos tys2), c)
mapVariantB f (Variant n (ConNamed fields omitted)) =
  let (fs2, c) = mapFieldsB f fields
  (Variant n (ConNamed fs2 omitted), c)

mapFieldsB : (Ty -> (Ty, Bool)) -> List Field -> (List Field, Bool)
mapFieldsB _ [] = ([], False)
mapFieldsB f ((Field n t) :: rest) =
  let (t2, c1) = mapTyFull f t
  let (rest2, c2) = mapFieldsB f rest
  (Field n t2 :: rest2, c1 || c2)

mapPropParamsB : (Ty -> (Ty, Bool)) -> List PropParam -> (List PropParam, Bool)
mapPropParamsB _ [] = ([], False)
mapPropParamsB f ((PropParam n l b t) :: rest) =
  let (t2, c1) = mapTyFull f t
  let (rest2, c2) = mapPropParamsB f rest
  (PropParam n l b t2 :: rest2, c1 || c2)

mapIfaceMethodsB : (Ty -> (Ty, Bool)) ->
  List IfaceMethod ->
  (List IfaceMethod, Bool)
mapIfaceMethodsB _ [] = ([], False)
mapIfaceMethodsB f (m :: ms) =
  let (m2, c1) = mapIfaceMethodB f m
  let (ms2, c2) = mapIfaceMethodsB f ms
  (m2 :: ms2, c1 || c2)

mapIfaceMethodB : (Ty -> (Ty, Bool)) -> IfaceMethod -> (IfaceMethod, Bool)
mapIfaceMethodB f (IfaceMethod n ty None mloc) =
  let (ty2, c) = mapTyFull f ty
  (IfaceMethod n ty2 None mloc, c)
mapIfaceMethodB f (IfaceMethod n ty (Some (MethodDefault cs)) mloc) =
  let (ty2, c1) = mapTyFull f ty
  let (cs2, c2) = mapFunClausesB f cs
  (IfaceMethod n ty2 (Some (MethodDefault cs2)) mloc, c1 || c2)

mapRequiresB : (Ty -> (Ty, Bool)) -> List Require -> (List Require, Bool)
mapRequiresB _ [] = ([], False)
-- #1110: record UPDATE, so an acquired occurrence identity survives the rewrite.
mapRequiresB f ((r@(Require { requireArgs = tys })) :: rest) =
  let (tys2, c1) = mapTyListB f tys
  let (rest2, c2) = mapRequiresB f rest
  (Require { r | requireArgs = tys2 } :: rest2, c1 || c2)

mapImplMethodsB : (Ty -> (Ty, Bool)) ->
  List ImplMethod ->
  (List ImplMethod, Bool)
mapImplMethodsB _ [] = ([], False)
mapImplMethodsB f ((ImplMethod n ps e) :: rest) =
  let (e2, c1) = mapTyInExpr f e
  let (rest2, c2) = mapImplMethodsB f rest
  (ImplMethod n ps e2 :: rest2, c1 || c2)

mapLetBindsB : (Ty -> (Ty, Bool)) -> List LetBind -> (List LetBind, Bool)
mapLetBindsB _ [] = ([], False)
mapLetBindsB f ((LetBind n clauses site bid) :: rest) =
  let (cs2, c1) = mapFunClausesB f clauses
  let (rest2, c2) = mapLetBindsB f rest
  (LetBind n cs2 site bid :: rest2, c1 || c2)

-- Rewrite one clause's body, keeping its parameter patterns.
export
mapFunClause : (Expr -> Expr) -> FunClause -> FunClause
mapFunClause g (FunClause ps b) = FunClause ps (g b)

mapFunClausesB : (Ty -> (Ty, Bool)) -> List FunClause -> (List FunClause, Bool)
mapFunClausesB _ [] = ([], False)
mapFunClausesB f ((FunClause ps e) :: rest) =
  let (e2, c1) = mapTyInExpr f e
  let (rest2, c2) = mapFunClausesB f rest
  (FunClause ps e2 :: rest2, c1 || c2)

-- ── generic Expr traversal (TOTAL over ast.mdk's Expr) ───────────────────────
-- Ty appears in an Expr ONLY at `EAnnot`/`EHeadAnnot`, but every Expr-carrying
-- constructor must be walked to REACH them.  This mirrors desugar.mdk's `mapKids`
-- constructor-for-constructor (kept in lockstep with the AST — a new Expr node
-- there makes THIS match non-exhaustive — a WARNING at exit 0, see the section
-- header above; NOT a build error), but threads the
-- change flag purely.  Site fields and the ids of
-- EBinOp/EUnOp/ENumLit/EWideLit/EFieldAccess/ERecordUpdate/EMethodAt/EDictAt, are
-- carried through unchanged.
export
mapTyInExpr : (Ty -> (Ty, Bool)) -> Expr -> (Expr, Bool)
mapTyInExpr _ (ELit l) = (ELit l, False)
mapTyInExpr _ (EVar n) = (EVar n, False)
mapTyInExpr f (EApp a b) =
  let (a2, ca) = mapTyInExpr f a
  let (b2, cb) = mapTyInExpr f b
  (EApp a2 b2, ca || cb)
mapTyInExpr f (ELam ps b) =
  let (ps2, c1) = mapTyInPats f ps
  let (b2, c2) = mapTyInExpr f b
  (ELam ps2 b2, c1 || c2)
mapTyInExpr f (ELet m r p e1 e2) =
  let (e1b, c1) = mapTyInExpr f e1
  let (e2b, c2) = mapTyInExpr f e2
  (ELet m r p e1b e2b, c1 || c2)
mapTyInExpr f (EMatch e0 arms) =
  let (e0b, c1) = mapTyInExpr f e0
  let (arms2, c2) = mapArmsB f arms
  (EMatch e0b arms2, c1 || c2)
mapTyInExpr f (EIf c t el) =
  let (cb, c1) = mapTyInExpr f c
  let (tb, c2) = mapTyInExpr f t
  let (elb, c3) = mapTyInExpr f el
  (EIf cb tb elb, c1 || c2 || c3)
mapTyInExpr f (EBinOp op a b r) =
  let (a2, ca) = mapTyInExpr f a
  let (b2, cb) = mapTyInExpr f b
  (EBinOp op a2 b2 r, ca || cb)
mapTyInExpr f (EUnOp op a r) =
  let (a2, c) = mapTyInExpr f a
  (EUnOp op a2 r, c)
mapTyInExpr f (EInfix op a b) =
  let (a2, ca) = mapTyInExpr f a
  let (b2, cb) = mapTyInExpr f b
  (EInfix op a2 b2, ca || cb)
mapTyInExpr f (EFieldAccess e0 n r) =
  let (e0b, c) = mapTyInExpr f e0
  (EFieldAccess e0b n r, c)
mapTyInExpr f (ETuple es) =
  let (es2, c) = mapExprsB f es
  (ETuple es2, c)
mapTyInExpr f (EListLit es) =
  let (es2, c) = mapExprsB f es
  (EListLit es2, c)
mapTyInExpr f (EArrayLit es) =
  let (es2, c) = mapExprsB f es
  (EArrayLit es2, c)
mapTyInExpr f (ERangeList lo hi incl) =
  let (lo2, c1) = mapTyInExpr f lo
  let (hi2, c2) = mapTyInExpr f hi
  (ERangeList lo2 hi2 incl, c1 || c2)
mapTyInExpr f (ERangeArray lo hi incl) =
  let (lo2, c1) = mapTyInExpr f lo
  let (hi2, c2) = mapTyInExpr f hi
  (ERangeArray lo2 hi2 incl, c1 || c2)
mapTyInExpr f (ESlice e0 lo hi incl) =
  let (e0b, c1) = mapTyInExpr f e0
  let (lo2, c2) = mapTyInExpr f lo
  let (hi2, c3) = mapTyInExpr f hi
  (ESlice e0b lo2 hi2 incl, c1 || c2 || c3)
mapTyInExpr f (ELetGroup binds e2) =
  let (bs2, c1) = mapLetBindsB f binds
  let (e2b, c2) = mapTyInExpr f e2
  (ELetGroup bs2 e2b, c1 || c2)
mapTyInExpr _ (ESection (SecBare op at)) = (ESection (SecBare op at), False)
mapTyInExpr f (ESection (SecRight op e0 at)) =
  let (e0b, c) = mapTyInExpr f e0
  (ESection (SecRight op e0b at), c)
mapTyInExpr f (ESection (SecLeft e0 op at)) =
  let (e0b, c) = mapTyInExpr f e0
  (ESection (SecLeft e0b op at), c)
mapTyInExpr f (EIndex e0 i) =
  let (e0b, c1) = mapTyInExpr f e0
  let (i2, c2) = mapTyInExpr f i
  (EIndex e0b i2, c1 || c2)
mapTyInExpr f (EAnnot e0 t) =
  let (e0b, c1) = mapTyInExpr f e0
  let (t2, c2) = mapTyFull f t
  (EAnnot e0b t2, c1 || c2)
mapTyInExpr f (EHeadAnnot e0 t) =
  let (e0b, c1) = mapTyInExpr f e0
  let (t2, c2) = mapTyFull f t
  (EHeadAnnot e0b t2, c1 || c2)
mapTyInExpr f (EBlock stmts) =
  let (ss2, c) = mapDoStmtsB f stmts
  (EBlock ss2, c)
mapTyInExpr f (EDo d stmts) =
  let (ss2, c) = mapDoStmtsB f stmts
  (EDo d ss2, c)
mapTyInExpr f (EStringInterp parts) =
  let (ps2, c) = mapInterpsB f parts
  (EStringInterp ps2, c)
mapTyInExpr f (EGuards arms) =
  let (as2, c) = mapGuardArmsB f arms
  (EGuards as2, c)
mapTyInExpr f (ERecordCreate n org fs) =
  let (fs2, c) = mapFieldAssignsB f fs
  (ERecordCreate n org fs2, c)
mapTyInExpr f (ERecordUpdate e0 fs r) =
  let (e0b, c1) = mapTyInExpr f e0
  let (fs2, c2) = mapFieldAssignsB f fs
  (ERecordUpdate e0b fs2 r, c1 || c2)
mapTyInExpr f (EVariantUpdate cn org e0 fs) =
  let (e0b, c1) = mapTyInExpr f e0
  let (fs2, c2) = mapFieldAssignsB f fs
  (EVariantUpdate cn org e0b fs2, c1 || c2)
mapTyInExpr f (EMapLit n kvs) =
  let (kvs2, c) = mapKvsB f kvs
  (EMapLit n kvs2, c)
mapTyInExpr f (ESetLit n es) =
  let (es2, c) = mapExprsB f es
  (ESetLit n es2, c)
mapTyInExpr f (EAsPat n e0) =
  let (e0b, c) = mapTyInExpr f e0
  (EAsPat n e0b, c)
mapTyInExpr f (EOrPat es) =
  let (es2, c) = mapExprsB f es
  (EOrPat es2, c)
mapTyInExpr _ (EMethodRef n) = (EMethodRef n, False)
mapTyInExpr _ (EDictApp n) = (EDictApp n, False)
mapTyInExpr _ (EVarAt n a) = (EVarAt n a, False)
-- A resolve-stamped variable occurrence.  It carries no Ty and no Expr
-- child, so this is a passthrough — but the arm is NOT optional: without it the
-- match is non-exhaustive, and `frontend.resolve`'s origin stamper walks
-- trees that `stampExpr` can have rewritten.  (It was genuinely
-- missing while this traversal lived in `tools/codemod.mdk`, where only
-- freshly-PARSED trees — which never hold an `ERef` — ever reached it.)
mapTyInExpr _ (ERef n r) = (ERef n r, False)
mapTyInExpr _ (EMethodAt n r ev) = (EMethodAt n r ev, False)
mapTyInExpr _ (EDictAt n r ev) = (EDictAt n r ev, False)
mapTyInExpr f (ELoc l e) =
  let (e2, c) = mapTyInExpr f e
  (ELoc l e2, c)
mapTyInExpr f (EDoOrigin l e) =
  let (e2, c) = mapTyInExpr f e
  (EDoOrigin l e2, c)
mapTyInExpr _ (ENumLit n ev lx) = (ENumLit n ev lx, False)
mapTyInExpr _ (EWideLit hi lo ev lx) = (EWideLit hi lo ev lx, False)

-- The written types of a pattern are its annotations (`PAnn`), which only the
-- parser's binding positions hold: lambda parameters, do-binds and guard-binds.
-- A pattern without one is returned as it is.
mapTyInPat : (Ty -> (Ty, Bool)) -> Pat -> (Pat, Bool)
mapTyInPat f p = if patHasAnnot p then mapAnnotsInPat f p else (p, False)

mapTyInPats : (Ty -> (Ty, Bool)) -> List Pat -> (List Pat, Bool)
mapTyInPats f ps =
  if any patHasAnnot ps then mapAnnotsInPats f ps else (ps, False)

mapAnnotsInPat : (Ty -> (Ty, Bool)) -> Pat -> (Pat, Bool)
mapAnnotsInPat f (PAnn p t) =
  let (p2, c1) = mapAnnotsInPat f p
  let (t2, c2) = mapTyFull f t
  (PAnn p2 t2, c1 || c2)
mapAnnotsInPat f (PCon c org ps) =
  let (ps2, ch) = mapAnnotsInPats f ps
  (PCon c org ps2, ch)
mapAnnotsInPat f (PCons h t) =
  let (h2, c1) = mapAnnotsInPat f h
  let (t2, c2) = mapAnnotsInPat f t
  (PCons h2 t2, c1 || c2)
mapAnnotsInPat f (PTuple ps) =
  let (ps2, ch) = mapAnnotsInPats f ps
  (PTuple ps2, ch)
mapAnnotsInPat f (PList ps) =
  let (ps2, ch) = mapAnnotsInPats f ps
  (PList ps2, ch)
mapAnnotsInPat f (PAs x l bid p) =
  let (p2, ch) = mapAnnotsInPat f p
  (PAs x l bid p2, ch)
mapAnnotsInPat f (POr ps) =
  let (ps2, ch) = mapAnnotsInPats f ps
  (POr ps2, ch)
mapAnnotsInPat f (PRec n org fields open) =
  let (fs2, ch) = mapAnnotsInFields f fields
  (PRec n org fs2 open, ch)
mapAnnotsInPat f (PLoc l p) =
  let (p2, ch) = mapAnnotsInPat f p
  (PLoc l p2, ch)
mapAnnotsInPat _ p = (p, False)

mapAnnotsInPats : (Ty -> (Ty, Bool)) -> List Pat -> (List Pat, Bool)
mapAnnotsInPats _ [] = ([], False)
mapAnnotsInPats f (p :: ps) =
  let (p2, c1) = mapAnnotsInPat f p
  let (ps2, c2) = mapAnnotsInPats f ps
  (p2 :: ps2, c1 || c2)

mapAnnotsInFields : (Ty -> (Ty, Bool)) ->
  List RecPatField ->
  (List RecPatField, Bool)
mapAnnotsInFields _ [] = ([], False)
mapAnnotsInFields f ((RecPatField n l bid (Some p)) :: rest) =
  let (p2, c1) = mapAnnotsInPat f p
  let (rest2, c2) = mapAnnotsInFields f rest
  (RecPatField n l bid (Some p2) :: rest2, c1 || c2)
mapAnnotsInFields f (field :: rest) =
  let (rest2, c) = mapAnnotsInFields f rest
  (field :: rest2, c)

mapExprsB : (Ty -> (Ty, Bool)) -> List Expr -> (List Expr, Bool)
mapExprsB _ [] = ([], False)
mapExprsB f (e :: es) =
  let (e2, c1) = mapTyInExpr f e
  let (es2, c2) = mapExprsB f es
  (e2 :: es2, c1 || c2)

mapArmsB : (Ty -> (Ty, Bool)) -> List Arm -> (List Arm, Bool)
mapArmsB _ [] = ([], False)
mapArmsB f ((Arm p gs b) :: rest) =
  let (p2, c0) = mapTyInPat f p
  let (gs2, c1) = mapGuardsB f gs
  let (b2, c2) = mapTyInExpr f b
  let (rest2, c3) = mapArmsB f rest
  (Arm p2 gs2 b2 :: rest2, c0 || c1 || c2 || c3)

mapGuardsB : (Ty -> (Ty, Bool)) -> List Guard -> (List Guard, Bool)
mapGuardsB _ [] = ([], False)
mapGuardsB f ((GBool g) :: rest) =
  let (g2, c1) = mapTyInExpr f g
  let (rest2, c2) = mapGuardsB f rest
  (GBool g2 :: rest2, c1 || c2)
mapGuardsB f ((GBind p g) :: rest) =
  let (p2, c0) = mapTyInPat f p
  let (g2, c1) = mapTyInExpr f g
  let (rest2, c2) = mapGuardsB f rest
  (GBind p2 g2 :: rest2, c0 || c1 || c2)

mapGuardArmsB : (Ty -> (Ty, Bool)) -> List GuardArm -> (List GuardArm, Bool)
mapGuardArmsB _ [] = ([], False)
mapGuardArmsB f ((GuardArm gs b) :: rest) =
  let (gs2, c1) = mapGuardsB f gs
  let (b2, c2) = mapTyInExpr f b
  let (rest2, c3) = mapGuardArmsB f rest
  (GuardArm gs2 b2 :: rest2, c1 || c2 || c3)

mapDoStmtsB : (Ty -> (Ty, Bool)) -> List DoStmt -> (List DoStmt, Bool)
mapDoStmtsB _ [] = ([], False)
mapDoStmtsB f (s :: ss) =
  let (s2, c1) = mapDoStmtB f s
  let (ss2, c2) = mapDoStmtsB f ss
  (s2 :: ss2, c1 || c2)

mapDoStmtB : (Ty -> (Ty, Bool)) -> DoStmt -> (DoStmt, Bool)
mapDoStmtB f (DoExpr e) =
  let (e2, c) = mapTyInExpr f e
  (DoExpr e2, c)
mapDoStmtB f (DoBind p e) =
  let (p2, c1) = mapTyInPat f p
  let (e2, c2) = mapTyInExpr f e
  (DoBind p2 e2, c1 || c2)
mapDoStmtB f (DoLet m r p e site) =
  let (e2, c) = mapTyInExpr f e
  (DoLet m r p e2 site, c)
mapDoStmtB f (DoAssign x e) =
  let (e2, c) = mapTyInExpr f e
  (DoAssign x e2, c)

mapInterpsB : (Ty -> (Ty, Bool)) -> List InterpPart -> (List InterpPart, Bool)
mapInterpsB _ [] = ([], False)
mapInterpsB f ((InterpStr s) :: rest0) =
  -- InterpStr carries no Expr; recurse the rest with the real transform.
  let (rest2, c) = mapInterpsB f rest0
  (InterpStr s :: rest2, c)
mapInterpsB f ((InterpExpr e) :: rest) =
  let (e2, c1) = mapTyInExpr f e
  let (rest2, c2) = mapInterpsB f rest
  (InterpExpr e2 :: rest2, c1 || c2)

mapFieldAssignsB : (Ty -> (Ty, Bool)) ->
  List FieldAssign ->
  (List FieldAssign, Bool)
mapFieldAssignsB _ [] = ([], False)
mapFieldAssignsB f ((FieldAssign n v) :: rest) =
  let (v2, c1) = mapTyInExpr f v
  let (rest2, c2) = mapFieldAssignsB f rest
  (FieldAssign n v2 :: rest2, c1 || c2)

-- The value of one field assignment, rewritten by [g].
export
mapFieldAssign : (Expr -> Expr) -> FieldAssign -> FieldAssign
mapFieldAssign g (FieldAssign n v) = FieldAssign n (g v)

mapKvsB : (Ty -> (Ty, Bool)) -> List (Expr, Expr) -> (List (Expr, Expr), Bool)
mapKvsB _ [] = ([], False)
mapKvsB f ((k, v) :: rest) =
  let (k2, c1) = mapTyInExpr f k
  let (v2, c2) = mapTyInExpr f v
  let (rest2, c3) = mapKvsB f rest
  ((k2, v2) :: rest2, c1 || c2 || c3)

-- One test sibling and the subject whose full view it gets: both are module ids.
-- A graph's pairs hold one per `*_test.mdk` module whose subject the graph
-- loaded; the loader classifies each by location.  A subject has at most one
-- sibling, so either id finds its pair (`frontend.visibility.subjectOf`).
public export data SiblingPair = SiblingPair {
  spSibling : String,
  spSubject : String,
}

-- The prelude method each operator is written for.  The typechecker routes an
-- operator through these (`types/tc_occurrence.mdk`), and a tool that lists the uses
-- of a method counts the operators that call it (`tools/agent_symbols.mdk`).

-- The `Num` method an arithmetic operator calls.
export
arithDispatchMethod : String -> Option String
arithDispatchMethod "+" = Some "add"
arithDispatchMethod "-" = Some "sub"
arithDispatchMethod "*" = Some "mul"
arithDispatchMethod "/" = Some "div"
arithDispatchMethod "%" = Some "rem"
arithDispatchMethod _ = None

-- The method a comparison or `++` calls: `Eq`'s, `Ord`'s, or `Semigroup`'s `append`.
export
binopMethod : String -> Option String
binopMethod "==" = Some "eq"
binopMethod "/=" = Some "eq"
binopMethod "<" = Some "lt"
binopMethod ">" = Some "gt"
binopMethod "<=" = Some "lte"
binopMethod ">=" = Some "gte"
binopMethod "++" = Some "append"
binopMethod _ = None

-- The class method a binary operator dispatches through: the arithmetic methods
-- (`arithDispatchMethod`) first, then the comparison/append ones (`binopMethod`).  The two
-- operator sets are disjoint, so the order does not change any answer.
export
binopDispatchMethod : String -> Option String
binopDispatchMethod op = match arithDispatchMethod op
  Some method => Some method
  None => binopMethod op

-- Unary minus is `Num`'s `negate`.  `!` calls no method: it reads a `Ref`.
export
unopMethod : String -> Option String
unopMethod "-" = Some "negate"
unopMethod _ = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "Lit" () ((variant "LInt" (ConPos (TyCon "Int"))) (variant "LFloat" (ConPos (TyCon "Float"))) (variant "LU64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "LI64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "LString" (ConPos (TyCon "String"))) (variant "LChar" (ConPos (TyCon "String"))) (variant "LByte" (ConPos (TyCon "Int"))) (variant "LBool" (ConPos (TyCon "Bool"))) (variant "LUnit" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Lit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LInt" (PVar "$der$a0")) (PCon "LInt" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LFloat" (PVar "$der$a0")) (PCon "LFloat" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LU64" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LU64" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "LI64" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LI64" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "LString" (PVar "$der$a0")) (PCon "LString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LChar" (PVar "$der$a0")) (PCon "LChar" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LByte" (PVar "$der$a0")) (PCon "LByte" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LBool" (PVar "$der$a0")) (PCon "LBool" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LUnit") (PCon "LUnit")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Loc" () ((variant "Loc" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Loc")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Loc" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "Loc" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DTypeSig true "locLine" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locLine" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig true "noDeclLoc" (TyCon "Loc"))
(DFunDef false "noDeclLoc" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))
(DTypeSig true "declHeadSite" (TyCon "Loc"))
(DFunDef false "declHeadSite" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<declaration head>"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "variantArity" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "variantArity" ((PCon "Variant" (PVar "n") (PCon "ConPos" (PVar "tys")))) (ETuple (EVar "n") (EApp (EVar "length") (EVar "tys"))))
(DFunDef false "variantArity" ((PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fs") PWild))) (ETuple (EVar "n") (EApp (EVar "length") (EVar "fs"))))
(DData Public "TyConOrigin" () ((variant "OriginUnresolved" (ConPos)) (variant "OriginBuiltin" (ConPos)) (variant "OriginModule" (ConPos (TyCon "String")))) ())
(DTypeSig true "ifaceIdentity" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceIdentity" ((PCon "OriginModule" (PVar "m")) (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "ifaceIdentity" ((PCon "OriginUnresolved") PWild) (ELit (LString "")))
(DFunDef false "ifaceIdentity" ((PCon "OriginBuiltin") PWild) (ELit (LString "")))
(DTypeSig true "identityName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "identityName" ((PVar "key")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "::"))) (EVar "key")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp ">" (EVar "at") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "key"))) (EVar "key"))) (arm PWild () (EVar "key"))))
(DTypeSig true "ifaceIdMatches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ifaceIdMatches" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "/=" (EVar "a") (ELit (LString ""))) (EBinOp "==" (EVar "a") (EVar "b"))))
(DTypeSig true "defaultReceiverDict" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "defaultReceiverDict" ((PVar "method")) (EBinOp "++" (EBinOp "++" (ELit (LString "$self_")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DData Public "Ns" () ((variant "NsType" (ConPos)) (variant "NsIface" (ConPos)) (variant "NsMethod" (ConPos)) (variant "NsCtor" (ConPos)) (variant "NsField" (ConPos)) (variant "NsValue" (ConPos)) (variant "NsEffect" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Ns")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NsType") (PCon "NsType")) () (EVar "True")) (arm (PTuple (PCon "NsIface") (PCon "NsIface")) () (EVar "True")) (arm (PTuple (PCon "NsMethod") (PCon "NsMethod")) () (EVar "True")) (arm (PTuple (PCon "NsCtor") (PCon "NsCtor")) () (EVar "True")) (arm (PTuple (PCon "NsField") (PCon "NsField")) () (EVar "True")) (arm (PTuple (PCon "NsValue") (PCon "NsValue")) () (EVar "True")) (arm (PTuple (PCon "NsEffect") (PCon "NsEffect")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Ns")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NsType") (PCon "NsType")) () (EVar "Eq")) (arm (PTuple (PCon "NsType") (PCon "NsIface")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsMethod")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsCtor")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsIface") (PCon "NsIface")) () (EVar "Eq")) (arm (PTuple (PCon "NsIface") (PCon "NsMethod")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsCtor")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsMethod") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsMethod") (PCon "NsMethod")) () (EVar "Eq")) (arm (PTuple (PCon "NsMethod") (PCon "NsCtor")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsCtor") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsCtor") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsCtor") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsCtor") (PCon "NsCtor")) () (EVar "Eq")) (arm (PTuple (PCon "NsCtor") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsCtor") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsCtor") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsField") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsCtor")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsField")) () (EVar "Eq")) (arm (PTuple (PCon "NsField") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsField") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsValue") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsCtor")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsField")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsValue")) () (EVar "Eq")) (arm (PTuple (PCon "NsValue") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsEffect") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsCtor")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsField")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsValue")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsEffect")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Ns")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NsType") () (ELit (LString "NsType"))) (arm (PCon "NsIface") () (ELit (LString "NsIface"))) (arm (PCon "NsMethod") () (ELit (LString "NsMethod"))) (arm (PCon "NsCtor") () (ELit (LString "NsCtor"))) (arm (PCon "NsField") () (ELit (LString "NsField"))) (arm (PCon "NsValue") () (ELit (LString "NsValue"))) (arm (PCon "NsEffect") () (ELit (LString "NsEffect")))))))
(DData Abstract "IdentOrigin" () ((variant "IdentBuiltin" (ConPos)) (variant "IdentModule" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "IdentOrigin")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IdentBuiltin") (PCon "IdentBuiltin")) () (EVar "True")) (arm (PTuple (PCon "IdentModule" (PVar "$der$a0")) (PCon "IdentModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "IdentOrigin")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IdentBuiltin") (PCon "IdentBuiltin")) () (EVar "Eq")) (arm (PTuple (PCon "IdentBuiltin") (PCon "IdentModule" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "IdentModule" (PVar "$der$a0")) (PCon "IdentBuiltin")) () (EVar "Gt")) (arm (PTuple (PCon "IdentModule" (PVar "$der$a0")) (PCon "IdentModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "IdentOrigin")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IdentBuiltin") () (ELit (LString "IdentBuiltin"))) (arm (PCon "IdentModule" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "IdentModule ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "identOriginFold" (TyFun (TyVar "a") (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "IdentOrigin") (TyVar "a")))))
(DFunDef false "identOriginFold" ((PVar "onBuiltin") PWild (PCon "IdentBuiltin")) (EVar "onBuiltin"))
(DFunDef false "identOriginFold" (PWild (PVar "onModule") (PCon "IdentModule" (PVar "mid"))) (EApp (EVar "onModule") (EVar "mid")))
(DTypeSig true "identOriginBuiltin" (TyCon "IdentOrigin"))
(DFunDef false "identOriginBuiltin" () (EVar "IdentBuiltin"))
(DData Public "Ident" () ((variant "Ident" (ConPos (TyCon "Ns") (TyCon "IdentOrigin") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Ident")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Ident" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Ident" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Ord" ((TyCon "Ident")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Ident" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Ident" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "Ident")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Ident" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ident ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "ModuleHome" () ((variant "StdlibHome" (ConPos)) (variant "RootHome" (ConPos (TyCon "String"))) (variant "DependencyHome" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ModuleHome")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibHome") (PCon "StdlibHome")) () (EVar "True")) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "RootHome" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "ModuleHome")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibHome") (PCon "StdlibHome")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibHome") (PCon "RootHome" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "StdlibHome") (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Lt")) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "StdlibHome")) () (EVar "Gt")) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "RootHome" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Lt")) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "StdlibHome")) () (EVar "Gt")) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "RootHome" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "ModuleHome")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "StdlibHome") () (ELit (LString "StdlibHome"))) (arm (PCon "RootHome" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RootHome ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DependencyHome ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ModuleId" () ((variant "ModuleAt" (ConPos (TyCon "ModuleHome") (TyApp (TyCon "List") (TyCon "String")))) (variant "ModuleFile" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ModuleId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ModuleFile" (PVar "$der$a0")) (PCon "ModuleFile" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "ModuleId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PTuple (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleFile" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "ModuleFile" (PVar "$der$a0")) (PCon "ModuleAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Gt")) (arm (PTuple (PCon "ModuleFile" (PVar "$der$a0")) (PCon "ModuleFile" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "ModuleId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleAt ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ModuleFile" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ModuleFile ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "moduleKey" (TyFun (TyCon "ModuleId") (TyCon "String")))
(DFunDef false "moduleKey" ((PCon "ModuleAt" (PCon "DependencyHome" (PVar "name") PWild) (PVar "segments"))) (EApp (EApp (EVar "join") (ELit (LString "."))) (EBinOp "::" (EVar "name") (EVar "segments"))))
(DFunDef false "moduleKey" ((PCon "ModuleAt" PWild (PVar "segments"))) (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "segments")))
(DFunDef false "moduleKey" ((PCon "ModuleFile" (PVar "path"))) (EVar "path"))
(DTypeSig true "identOriginOf" (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "IdentOrigin"))))
(DFunDef false "identOriginOf" ((PCon "OriginUnresolved")) (EVar "None"))
(DFunDef false "identOriginOf" ((PCon "OriginBuiltin")) (EApp (EVar "Some") (EVar "IdentBuiltin")))
(DFunDef false "identOriginOf" ((PCon "OriginModule" (PVar "mid"))) (EIf (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "IdentModule") (EVar "mid")))))
(DTypeSig true "mkIdent" (TyFun (TyCon "Ns") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ident"))))))
(DFunDef false "mkIdent" ((PVar "ns") (PVar "origin") (PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "io")) (EApp (EApp (EApp (EVar "Ident") (EVar "ns")) (EVar "io")) (EVar "name")))) (EApp (EVar "identOriginOf") (EVar "origin"))))
(DTypeSig true "identModule" (TyFun (TyCon "Ident") (TyCon "String")))
(DFunDef false "identModule" ((PCon "Ident" PWild (PVar "origin") PWild)) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString "core"))) (ELam ((PVar "m")) (EVar "m"))) (EVar "origin")))
(DData Public "TabKey" () ((variant "TkIdent" (ConPos (TyCon "Ident"))) (variant "TkBare" (ConPos (TyCon "Ns") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "TabKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TkIdent" (PVar "$der$a0")) (PCon "TkIdent" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TkBare" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "TabKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TkIdent" (PVar "$der$a0")) (PCon "TkIdent" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TkIdent" (PVar "$der$a0")) (PCon "TkBare" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Lt")) (arm (PTuple (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TkIdent" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TkBare" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "TabKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TkIdent" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TkIdent ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TkBare ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "tabKeyOf" (TyFun (TyCon "Ns") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "TabKey")))))
(DFunDef false "tabKeyOf" ((PVar "ns") (PVar "origin") (PVar "name")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EVar "origin")) (EVar "name")) (arm (PCon "Some" (PVar "ident")) () (EApp (EVar "TkIdent") (EVar "ident"))) (arm (PCon "None") () (EApp (EApp (EVar "TkBare") (EVar "ns")) (EVar "name")))))
(DTypeSig true "tabKeyName" (TyFun (TyCon "TabKey") (TyCon "String")))
(DFunDef false "tabKeyName" ((PCon "TkIdent" (PCon "Ident" PWild PWild (PVar "name")))) (EVar "name"))
(DFunDef false "tabKeyName" ((PCon "TkBare" PWild (PVar "name"))) (EVar "name"))
(DTypeSig true "tabKeyEq" (TyFun (TyCon "TabKey") (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "tabKeyEq" ((PCon "TkIdent" (PCon "Ident" (PVar "ns1") (PVar "o1") (PVar "n1"))) (PCon "TkIdent" (PCon "Ident" (PVar "ns2") (PVar "o2") (PVar "n2")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EBinOp "==" (EVar "ns1") (EVar "ns2"))) (EBinOp "==" (EVar "o1") (EVar "o2"))))
(DFunDef false "tabKeyEq" ((PCon "TkBare" (PVar "ns1") (PVar "n1")) (PCon "TkBare" (PVar "ns2") (PVar "n2"))) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EBinOp "==" (EVar "ns1") (EVar "ns2"))))
(DFunDef false "tabKeyEq" (PWild PWild) (EVar "False"))
(DTypeSig true "lookupTab" (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "lookupTab" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupTab" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupTab") (EVar "k")) (EVar "rest"))))
(DTypeSig true "tabHasName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyCon "Bool"))))
(DFunDef false "tabHasName" (PWild (PList)) (EVar "False"))
(DFunDef false "tabHasName" ((PVar "n") (PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "tabKeyName") (EVar "k")) (EVar "n")) (EApp (EApp (EVar "tabHasName") (EVar "n")) (EVar "rest"))))
(DTypeSig true "sameTyConHead" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool"))))))
(DFunDef false "sameTyConHead" ((PVar "n1") (PVar "o1") (PVar "n2") (PVar "o2")) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EApp (EVar "not") (EApp (EApp (EVar "tyConIdsConflict") (EVar "o1")) (EVar "o2")))))
(DTypeSig false "tyConIdsConflict" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "TyConOrigin") (TyCon "Bool"))))
(DFunDef false "tyConIdsConflict" ((PCon "OriginBuiltin") (PCon "OriginModule" (PVar "mid"))) (EBinOp "/=" (EVar "mid") (ELit (LString ""))))
(DFunDef false "tyConIdsConflict" ((PCon "OriginModule" (PVar "mid")) (PCon "OriginBuiltin")) (EBinOp "/=" (EVar "mid") (ELit (LString ""))))
(DFunDef false "tyConIdsConflict" ((PCon "OriginModule" (PVar "m1")) (PCon "OriginModule" (PVar "m2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "m1") (ELit (LString ""))) (EBinOp "/=" (EVar "m2") (ELit (LString "")))) (EBinOp "/=" (EVar "m1") (EVar "m2"))))
(DFunDef false "tyConIdsConflict" (PWild PWild) (EVar "False"))
(DData Public "Ty" () ((variant "TyCon" (ConNamed (field "tyConName" (TyCon "String")) (field "tyConLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "tyConOrigin" (TyCon "TyConOrigin")))) (variant "TyVar" (ConPos (TyCon "String"))) (variant "TyApp" (ConPos (TyCon "Ty") (TyCon "Ty"))) (variant "TyFun" (ConPos (TyCon "Ty") (TyCon "Ty"))) (variant "TyTuple" (ConPos (TyApp (TyCon "List") (TyCon "Ty")))) (variant "TyEffect" (ConPos (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (variant "TyConstrained" (ConPos (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Ty"))) (variant "TyNamed" (ConPos (TyCon "String") (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (variant "TyQual" (ConPos (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TyRow" (ConPos (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TyAuth" (ConPos (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "EffAtomTy" () ((variant "EffAtomTy" (ConNamed (field "eatLabel" (TyCon "String")) (field "eatOrigin" (TyCon "TyConOrigin")) (field "eatParam" (TyCon "EffParamTy")) (field "eatLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "eatPattern" (TyCon "Bool"))))) ())
(DData Public "EffParamTy" () ((variant "EPTop" (ConPos)) (variant "EPLit" (ConPos (TyCon "String"))) (variant "EPName" (ConPos (TyCon "String"))) (variant "EPSet" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "EPProduct" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))) (variant "EPIn" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyCon "String")))) ())
(DTypeSig true "effAtomBare" (TyFun (TyCon "String") (TyCon "EffAtomTy")))
(DFunDef false "effAtomBare" ((PVar "l")) (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "l")) (fa "eatOrigin" (EVar "OriginUnresolved")) (fa "eatParam" (EVar "EPTop")) (fa "eatLoc" (EVar "None")) (fa "eatPattern" (EVar "False")))))
(DTypeSig true "patBoundNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patBoundNames" ((PVar "p")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EListLit)))
(DTypeSig false "patNamesOnto" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "patNamesOnto" ((PCon "PVar" (PVar "x") PWild PWild) (PVar "names")) (EBinOp "::" (EVar "x") (EVar "names")))
(DFunDef false "patNamesOnto" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps"))) (PVar "names")) (EApp (EApp (EVar "patListNamesOnto") (EVar "ps")) (EVar "names")))
(DFunDef false "patNamesOnto" ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "h")) (EApp (EApp (EVar "patNamesOnto") (EVar "t")) (EVar "names"))))
(DFunDef false "patNamesOnto" ((PCon "PAs" (PVar "x") PWild PWild (PVar "p")) (PVar "names")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EVar "names"))))
(DFunDef false "patNamesOnto" ((POr (PCon "POr" (PCons (PVar "p") PWild)) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EVar "names")))
(DFunDef false "patNamesOnto" ((PCon "PRec" PWild PWild (PVar "fields") PWild) (PVar "names")) (EApp (EApp (EVar "recPatNamesOnto") (EVar "fields")) (EVar "names")))
(DFunDef false "patNamesOnto" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList))) (PVar "names")) (EVar "names"))
(DTypeSig false "patListNamesOnto" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "patListNamesOnto" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "patListNamesOnto" ((PCons (PVar "p") (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EApp (EApp (EVar "patListNamesOnto") (EVar "rest")) (EVar "names"))))
(DTypeSig false "recPatNamesOnto" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "recPatNamesOnto" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "recPatNamesOnto" ((PCons (PCon "RecPatField" (PVar "label") PWild PWild (PCon "None")) (PVar "rest")) (PVar "names")) (EBinOp "::" (EVar "label") (EApp (EApp (EVar "recPatNamesOnto") (EVar "rest")) (EVar "names"))))
(DFunDef false "recPatNamesOnto" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p"))) (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EApp (EApp (EVar "recPatNamesOnto") (EVar "rest")) (EVar "names"))))
(DTypeSig false "recPatFieldNames" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recPatFieldNames" ((PCon "RecPatField" (PVar "label") PWild PWild (PCon "None"))) (EListLit (EVar "label")))
(DFunDef false "recPatFieldNames" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patBoundNames") (EVar "p")))
(DTypeSig true "patBinders" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "patBinders" ((PVar "p")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EListLit)))
(DTypeSig false "bindersOnto" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "bindersOnto" ((PCon "PVar" (PVar "x") PWild (PVar "b")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "x") (EVar "b")) (EVar "acc")))
(DFunDef false "bindersOnto" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps"))) (PVar "acc")) (EApp (EApp (EVar "bindersListOnto") (EVar "ps")) (EVar "acc")))
(DFunDef false "bindersOnto" ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "h")) (EApp (EApp (EVar "bindersOnto") (EVar "t")) (EVar "acc"))))
(DFunDef false "bindersOnto" ((PCon "PAs" (PVar "x") PWild (PVar "b") (PVar "p")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "x") (EVar "b")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EVar "acc"))))
(DFunDef false "bindersOnto" ((POr (PCon "POr" (PCons (PVar "p") PWild)) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EVar "acc")))
(DFunDef false "bindersOnto" ((PCon "PRec" PWild PWild (PVar "fields") PWild) (PVar "acc")) (EApp (EApp (EVar "recBindersOnto") (EVar "fields")) (EVar "acc")))
(DFunDef false "bindersOnto" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList))) (PVar "acc")) (EVar "acc"))
(DTypeSig false "bindersListOnto" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "bindersListOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bindersListOnto" ((PCons (PVar "p") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EApp (EApp (EVar "bindersListOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig false "recBindersOnto" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "recBindersOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "recBindersOnto" ((PCons (PCon "RecPatField" (PVar "label") PWild (PVar "b") (PCon "None")) (PVar "rest")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "label") (EVar "b")) (EApp (EApp (EVar "recBindersOnto") (EVar "rest")) (EVar "acc"))))
(DFunDef false "recBindersOnto" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p"))) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EApp (EApp (EVar "recBindersOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig true "patBindings" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patBindings" () (EVar "patBoundNames"))
(DTypeSig true "patHasOr" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patHasOr" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "patHasOr" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "ps")))
(DFunDef false "patHasOr" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "patHasOr") (EVar "a")) (EApp (EVar "patHasOr") (EVar "b"))))
(DFunDef false "patHasOr" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "ps")))
(DFunDef false "patHasOr" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "ps")))
(DFunDef false "patHasOr" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "patHasOr" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "any") (EVar "recFieldHasOr")) (EVar "fields")))
(DFunDef false "patHasOr" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "patHasOr" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig true "patHasAnnot" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patHasAnnot" ((PCon "PAnn" PWild PWild)) (EVar "True"))
(DFunDef false "patHasAnnot" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "patHasAnnot") (EVar "a")) (EApp (EVar "patHasAnnot") (EVar "b"))))
(DFunDef false "patHasAnnot" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patHasAnnot") (EVar "p")))
(DFunDef false "patHasAnnot" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "any") (EVar "recFieldHasAnnot")) (EVar "fields")))
(DFunDef false "patHasAnnot" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig false "recFieldHasAnnot" (TyFun (TyCon "RecPatField") (TyCon "Bool")))
(DFunDef false "recFieldHasAnnot" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patHasAnnot") (EVar "p")))
(DFunDef false "recFieldHasAnnot" (PWild) (EVar "False"))
(DTypeSig true "patAnnotTys" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "patAnnotTys" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EBinOp "::" (EVar "t") (EApp (EVar "patAnnotTys") (EVar "p"))))
(DFunDef false "patAnnotTys" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patAnnotTys") (EVar "a")) (EApp (EVar "patAnnotTys") (EVar "b"))))
(DFunDef false "patAnnotTys" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patAnnotTys") (EVar "p")))
(DFunDef false "patAnnotTys" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "flatMap") (EVar "recFieldAnnotTys")) (EVar "fields")))
(DFunDef false "patAnnotTys" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))
(DTypeSig false "recFieldAnnotTys" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "recFieldAnnotTys" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patAnnotTys") (EVar "p")))
(DFunDef false "recFieldAnnotTys" (PWild) (EListLit))
(DTypeSig false "recFieldHasOr" (TyFun (TyCon "RecPatField") (TyCon "Bool")))
(DFunDef false "recFieldHasOr" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "recFieldHasOr" (PWild) (EVar "False"))
(DTypeSig true "orCandidates" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orCandidates" ((PVar "p")) (EIf (EApp (EVar "patHasOr") (EVar "p")) (EApp (EVar "orExpand") (EVar "p")) (EListLit (EVar "p"))))
(DTypeSig true "orCount" (TyFun (TyCon "Pat") (TyCon "Int")))
(DFunDef false "orCount" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "p")) (EApp (EApp (EVar "satAdd") (EVar "n")) (EApp (EVar "orCount") (EVar "p"))))) (ELit (LInt 0))) (EVar "ps")))
(DFunDef false "orCount" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EVar "orCountProduct") (EVar "ps")))
(DFunDef false "orCount" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "satMul") (EApp (EVar "orCount") (EVar "h"))) (EApp (EVar "orCount") (EVar "t"))))
(DFunDef false "orCount" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "orCountProduct") (EVar "ps")))
(DFunDef false "orCount" ((PCon "PList" (PVar "ps"))) (EApp (EVar "orCountProduct") (EVar "ps")))
(DFunDef false "orCount" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "orCount") (EVar "p")))
(DFunDef false "orCount" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "f")) (EApp (EApp (EVar "satMul") (EVar "n")) (EApp (EVar "recFieldCount") (EVar "f"))))) (ELit (LInt 1))) (EVar "fields")))
(DFunDef false "orCount" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "orCount") (EVar "p")))
(DFunDef false "orCount" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit (LInt 1)))
(DTypeSig true "orCountProduct" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "orCountProduct" ((PVar "ps")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "p")) (EApp (EApp (EVar "satMul") (EVar "n")) (EApp (EVar "orCount") (EVar "p"))))) (ELit (LInt 1))) (EVar "ps")))
(DTypeSig false "recFieldCount" (TyFun (TyCon "RecPatField") (TyCon "Int")))
(DFunDef false "recFieldCount" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "orCount") (EVar "p")))
(DFunDef false "recFieldCount" (PWild) (ELit (LInt 1)))
(DTypeSig false "orCountCeiling" (TyCon "Int"))
(DFunDef false "orCountCeiling" () (ELit (LInt 1000000)))
(DTypeSig false "satAdd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "satAdd" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "min") (EVar "orCountCeiling")) (EBinOp "+" (EVar "a") (EVar "b"))))
(DTypeSig false "satMul" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "satMul" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "min") (EVar "orCountCeiling")) (EBinOp "*" (EVar "a") (EVar "b"))))
(DTypeSig false "orExpand" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orExpand" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "orExpand")) (EVar "ps")))
(DFunDef false "orExpand" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org"))) (EApp (EVar "orProduct") (EVar "ps"))))
(DFunDef false "orExpand" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoLet false false (PVar "ts") (EApp (EVar "orExpand") (EVar "t"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "h2")) (EApp (EApp (EVar "map") (EApp (EVar "PCons") (EVar "h2"))) (EVar "ts")))) (EApp (EVar "orExpand") (EVar "h"))))))
(DFunDef false "orExpand" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "map") (EVar "PTuple")) (EApp (EVar "orProduct") (EVar "ps"))))
(DFunDef false "orExpand" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "map") (EVar "PList")) (EApp (EVar "orProduct") (EVar "ps"))))
(DFunDef false "orExpand" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid"))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "orExpand" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EVar "map") (ELam ((PVar "fs")) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EVar "fs")) (EVar "open")))) (EApp (EVar "recFieldProduct") (EVar "fields"))))
(DFunDef false "orExpand" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EApp (EApp (EVar "PAnn") (EVar "q")) (EVar "t")))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "orExpand" ((PCon "PLoc" (PVar "l") (PVar "p"))) (EApp (EApp (EVar "map") (EApp (EVar "PLoc") (EVar "l"))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "orExpand" ((PVar "p")) (EListLit (EVar "p")))
(DTypeSig false "orProduct" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "orProduct" ((PList)) (EListLit (EListLit)))
(DFunDef false "orProduct" ((PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "orProduct") (EVar "ps"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "q")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "q") (EVar "$sec$s")))) (EVar "rest")))) (EApp (EVar "orExpand") (EVar "p"))))))
(DTypeSig false "recFieldProduct" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "RecPatField")))))
(DFunDef false "recFieldProduct" ((PList)) (EListLit (EListLit)))
(DFunDef false "recFieldProduct" ((PCons (PVar "f") (PVar "fs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "recFieldProduct") (EVar "fs"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "g") (EVar "$sec$s")))) (EVar "rest")))) (EApp (EVar "recFieldCandidates") (EVar "f"))))))
(DTypeSig false "recFieldCandidates" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "RecPatField"))))
(DFunDef false "recFieldCandidates" ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "q"))))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "recFieldCandidates" ((PVar "f")) (EListLit (EVar "f")))
(DTypeSig true "paramCandidates" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "paramCandidates" ((PVar "ps")) (EIf (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "ps")) (EApp (EVar "orProduct") (EVar "ps")) (EListLit (EVar "ps"))))
(DTypeSig true "armHasOr" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool"))))
(DFunDef false "armHasOr" ((PVar "pat") (PVar "guards")) (EBinOp "||" (EApp (EVar "patHasOr") (EVar "pat")) (EApp (EApp (EVar "any") (EVar "guardHasOr")) (EVar "guards"))))
(DTypeSig true "guardHasOr" (TyFun (TyCon "Guard") (TyCon "Bool")))
(DFunDef false "guardHasOr" ((PCon "GBind" (PVar "p") PWild)) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "guardHasOr" ((PCon "GBool" PWild)) (EVar "False"))
(DTypeSig true "recFieldBindings" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recFieldBindings" () (EVar "recPatFieldNames"))
(DTypeSig true "letBindName" (TyFun (TyCon "LetBind") (TyCon "String")))
(DFunDef false "letBindName" ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "declBinderNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declBinderNames" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "declBinderNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds")))
(DFunDef false "declBinderNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinderNames") (EVar "d")))
(DFunDef false "declBinderNames" (PWild) (EListLit))
(DTypeSig true "variantName" (TyFun (TyCon "Variant") (TyCon "String")))
(DFunDef false "variantName" ((PCon "Variant" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "fieldName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldName" ((PCon "Field" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "variantFieldTys" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "variantFieldTys" ((PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EVar "tys"))
(DFunDef false "variantFieldTys" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EVar "map") (EVar "fieldTyOf")) (EVar "fs")))
(DTypeSig false "fieldTyOf" (TyFun (TyCon "Field") (TyCon "Ty")))
(DFunDef false "fieldTyOf" ((PCon "Field" PWild (PVar "t"))) (EVar "t"))
(DTypeSig true "implMethodName" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodName" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig true "ifaceMethodName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "propParamName" (TyFun (TyCon "PropParam") (TyCon "String")))
(DFunDef false "propParamName" ((PCon "PropParam" (PVar "x") PWild PWild PWild)) (EVar "x"))
(DTypeSig true "isPathThrough" (TyFun (TyCon "Expr") (TyFun (TyCon "FieldAssign") (TyCon "Bool"))))
(DFunDef false "isPathThrough" ((PVar "base") (PCon "FieldAssign" PWild (PCon "ERecordUpdate" (PCon "EFieldAccess" (PVar "copy") PWild PWild) PWild PWild))) (EApp (EApp (EVar "sameSource") (EVar "base")) (EVar "copy")))
(DFunDef false "isPathThrough" (PWild PWild) (EVar "False"))
(DTypeSig false "sameSource" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "sameSource" ((PCon "ELoc" (PAs "a" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) PWild) (PCon "ELoc" (PVar "b") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "/=" (ETuple (EVar "line") (EVar "col")) (ETuple (EVar "endLine") (EVar "endCol")))))
(DFunDef false "sameSource" ((PCon "EFieldAccess" (PVar "a") (PVar "f") PWild) (PCon "EFieldAccess" (PVar "b") (PVar "g") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "g")) (EApp (EApp (EVar "sameSource") (EVar "a")) (EVar "b"))))
(DFunDef false "sameSource" (PWild PWild) (EVar "False"))
(DTypeSig true "stripLocE" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLocE" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripLocE") (EVar "e")))
(DFunDef false "stripLocE" ((PVar "e")) (EVar "e"))
(DTypeSig false "isWrittenLoc" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "isWrittenLoc" ((PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBinOp "||" (EBinOp "/=" (EVar "line") (EVar "endLine")) (EBinOp "/=" (EVar "col") (EVar "endCol"))))
(DTypeSig true "writtenLoc" (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "writtenLoc" ((PVar "loc")) (EIf (EApp (EVar "isWrittenLoc") (EVar "loc")) (EApp (EVar "Some") (EVar "loc")) (EVar "None")))
(DTypeSig true "placedPat" (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "placedPat" ((PVar "loc") (PVar "p")) (EIf (EBinOp "||" (EApp (EVar "holdsPlace") (EVar "p")) (EApp (EVar "not") (EApp (EVar "isWrittenLoc") (EVar "loc")))) (EVar "p") (EApp (EApp (EVar "PLoc") (EVar "loc")) (EVar "p"))))
(DTypeSig true "holdsPlace" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "holdsPlace" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PAs" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "True"))
(DFunDef false "holdsPlace" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig true "patLoc" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "patLoc" ((PCon "PLoc" (PVar "loc") PWild)) (EApp (EVar "Some") (EVar "loc")))
(DFunDef false "patLoc" ((POr (PCon "PVar" PWild (PVar "loc") PWild) (PCon "PAs" PWild (PVar "loc") PWild PWild))) (EApp (EVar "writtenLoc") (EVar "loc")))
(DFunDef false "patLoc" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "patLoc") (EVar "p")))
(DFunDef false "patLoc" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig true "stripLocP" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "stripLocP" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "stripLocP") (EVar "p")))
(DFunDef false "stripLocP" ((PVar "p")) (EVar "p"))
(DTypeSig true "dropPatPlaces" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "dropPatPlaces" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "dropPatPlaces") (EVar "p")))
(DFunDef false "dropPatPlaces" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EVar "dropPatPlaces") (EVar "h"))) (EApp (EVar "dropPatPlaces") (EVar "t"))))
(DFunDef false "dropPatPlaces" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "dropPatPlaces") (EVar "p"))))
(DFunDef false "dropPatPlaces" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (ELam ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EApp (EVar "map") (EVar "dropPatPlaces")) (EVar "sub"))))) (EVar "fields"))) (EVar "rest")))
(DFunDef false "dropPatPlaces" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "dropPatPlaces") (EVar "p"))) (EVar "t")))
(DFunDef false "dropPatPlaces" ((PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig true "isWildPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isWildPat" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isWildPat" (PWild) (EVar "False"))
(DTypeSig true "effectDeclUnstamped" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Decl")))))))
(DFunDef false "effectDeclUnstamped" ((PVar "pub") (PVar "name") (PVar "dom") (PVar "axes") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "pub")) (EVar "name")) (EVar "dom")) (EVar "axes")) (EVar "OriginUnresolved")) (EVar "loc")))
(DTypeSig true "effAtomWith" (TyFun (TyCon "String") (TyFun (TyCon "EffParamTy") (TyCon "EffAtomTy"))))
(DFunDef false "effAtomWith" ((PVar "l") (PVar "p")) (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "l")) (fa "eatOrigin" (EVar "OriginUnresolved")) (fa "eatParam" (EVar "p")) (fa "eatLoc" (EVar "None")) (fa "eatPattern" (EVar "False")))))
(DTypeSig true "effAtomAt" (TyFun (TyCon "String") (TyFun (TyCon "EffParamTy") (TyFun (TyCon "Loc") (TyCon "EffAtomTy")))))
(DFunDef false "effAtomAt" ((PVar "l") (PVar "p") (PVar "loc")) (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "l")) (fa "eatOrigin" (EVar "OriginUnresolved")) (fa "eatParam" (EVar "p")) (fa "eatLoc" (EApp (EVar "Some") (EVar "loc"))) (fa "eatPattern" (EVar "False")))))
(DTypeSig true "effAtomSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffAtomTy") (TyCon "String"))))
(DFunDef false "effAtomSurface" ((PVar "esc") (PVar "a")) (EBinOp "++" (EFieldAccess (EVar "a") "eatLabel") (EApp (EApp (EVar "effParamSurface") (EVar "esc")) (EFieldAccess (EVar "a") "eatParam"))))
(DTypeSig true "binderDomainSurface" (TyFun (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "String")))
(DFunDef false "binderDomainSurface" ((PCon "Some" (PVar "a"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " @")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "eatLabel"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "patternMark") (EFieldAccess (EVar "a") "eatPattern")))) (ELit (LString ""))))
(DFunDef false "binderDomainSurface" ((PCon "None")) (ELit (LString "")))
(DTypeSig true "authTermSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffParamTy") (TyCon "String"))))
(DFunDef false "authTermSurface" (PWild (PCon "EPTop")) (ELit (LString "*")))
(DFunDef false "authTermSurface" ((PVar "esc") (PVar "p")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "effParamSurface") (EVar "esc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "authTermsSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String"))))
(DFunDef false "authTermsSurface" ((PVar "esc") (PList (PVar "p"))) (EMatch (EVar "p") (arm (PCon "EPProduct" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "authTermSurface") (EVar "esc")) (EVar "p"))) (ELit (LString ")")))) (arm PWild () (EApp (EApp (EVar "authTermSurface") (EVar "esc")) (EVar "p")))))
(DFunDef false "authTermsSurface" ((PVar "esc") (PVar "ps")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "join") (ELit (LString " | "))) (EApp (EApp (EVar "map") (EApp (EVar "authTermSurface") (EVar "esc"))) (EVar "ps")))) (ELit (LString ")"))))
(DTypeSig true "ctorBindersSurface" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "String")))
(DFunDef false "ctorBindersSurface" ((PVar "binders")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "b")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EApp (EVar "snd") (EVar "b"))))) (ELit (LString ")"))))) (EVar "binders"))))
(DTypeSig true "ctorBindersSource" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "String")))
(DFunDef false "ctorBindersSource" ((PList)) (ELit (LString "")))
(DFunDef false "ctorBindersSource" ((PVar "binders")) (EBinOp "++" (EApp (EVar "ctorBindersSurface") (EVar "binders")) (ELit (LString " "))))
(DTypeSig true "effParamSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffParamTy") (TyCon "String"))))
(DFunDef false "effParamSurface" (PWild (PCon "EPTop")) (ELit (LString "")))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPLit" (PVar "s"))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "esc") (EVar "s"))))
(DFunDef false "effParamSurface" (PWild (PCon "EPName" (PVar "n"))) (EBinOp "++" (ELit (LString " ")) (EVar "n")))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPSet" (PVar "xs"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "effSetSurface") (EVar "esc")) (EVar "xs"))))
(DFunDef false "effParamSurface" (PWild (PCon "EPProduct" (PList))) (ELit (LString "")))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPProduct" (PVar "axes"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "effAxisSurface") (EVar "esc")) (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EVar "axes")))))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPIn" (PVar "l") PWild (PVar "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "esc") (EVar "s")))) (ELit (LString ""))))
(DTypeSig false "effAxisSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffParamTy") (TyCon "String"))))
(DFunDef false "effAxisSurface" ((PVar "esc") (PCon "EPLit" (PVar "s"))) (EApp (EVar "esc") (EVar "s")))
(DFunDef false "effAxisSurface" ((PVar "esc") (PCon "EPSet" (PVar "xs"))) (EApp (EApp (EVar "effSetSurface") (EVar "esc")) (EVar "xs")))
(DFunDef false "effAxisSurface" (PWild (PCon "EPName" (PVar "n"))) (EVar "n"))
(DFunDef false "effAxisSurface" (PWild (PCon "EPTop")) (ELit (LString "*")))
(DFunDef false "effAxisSurface" (PWild PWild) (ELit (LString "")))
(DTypeSig false "effSetSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "effSetSurface" ((PVar "esc") (PVar "xs")) (EBinOp "++" (EBinOp "++" (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "esc")) (EVar "xs")))) (ELit (LString "}"))))
(DTypeSig true "tyConUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Ty"))))
(DFunDef false "tyConUnresolved" ((PVar "n") (PVar "l")) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "l")) (fa "tyConOrigin" (EVar "OriginUnresolved")))))
(DTypeSig true "tyConBuiltin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Ty"))))
(DFunDef false "tyConBuiltin" ((PVar "n") (PVar "l")) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "l")) (fa "tyConOrigin" (EVar "OriginBuiltin")))))
(DData Public "Constraint" () ((variant "Constraint" (ConNamed (field "constraintHead" (TyCon "String")) (field "constraintArgs" (TyApp (TyCon "List") (TyCon "Ty"))) (field "constraintOrigin" (TyCon "TyConOrigin")) (field "constraintLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "constraintUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Constraint")))))
(DFunDef false "constraintUnresolved" ((PVar "iface") (PVar "args") (PVar "loc")) (ERecordCreate "Constraint" ((fa "constraintHead" (EVar "iface")) (fa "constraintArgs" (EVar "args")) (fa "constraintOrigin" (EVar "OriginUnresolved")) (fa "constraintLoc" (EVar "loc")))))
(DData Public "KindAnn" () ((variant "KindType" (ConPos)) (variant "KindEffect" (ConPos)) (variant "KindAuthority" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "KindArrow" (ConPos (TyCon "KindAnn") (TyCon "KindAnn")))) ())
(DTypeSig true "kindAuthorityUnstamped" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "KindAnn")))))
(DFunDef false "kindAuthorityUnstamped" ((PVar "l") (PVar "pat") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "KindAuthority") (EVar "l")) (EVar "OriginUnresolved")) (EVar "pat")) (EVar "loc")))
(DTypeSig true "patternMark" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "patternMark" ((PCon "True")) (ELit (LString "*")))
(DFunDef false "patternMark" ((PCon "False")) (ELit (LString "")))
(DTypeSig true "kindAnnSource" (TyFun (TyCon "KindAnn") (TyCon "String")))
(DFunDef false "kindAnnSource" ((PCon "KindType")) (ELit (LString "Type")))
(DFunDef false "kindAnnSource" ((PCon "KindEffect")) (ELit (LString "Effect")))
(DFunDef false "kindAnnSource" ((PCon "KindAuthority" (PVar "l") PWild (PVar "pat") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Authority ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "patternMark") (EVar "pat")))) (ELit (LString ""))))
(DFunDef false "kindAnnSource" ((PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "kindAnnArg") (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "b")))) (ELit (LString ""))))
(DTypeSig true "qualifierSource" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String"))))
(DFunDef false "qualifierSource" ((PVar "esc") (PList (PCon "EPSet" (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString "@(")) (EApp (EApp (EVar "authTermsSurface") (EVar "esc")) (EListLit (EApp (EVar "EPSet") (EVar "xs"))))) (ELit (LString ")"))))
(DFunDef false "qualifierSource" ((PVar "esc") (PVar "ps")) (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "authTermsSurface") (EVar "esc")) (EVar "ps"))))
(DTypeSig true "effParamNames" (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "effParamNames" ((PCon "EPName" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "effParamNames" ((PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EVar "effParamNames") (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
(DFunDef false "effParamNames" ((POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig true "authTermNames" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "authTermNames" ((PVar "ps")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPName" (PVar "n")) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (EVar "ps")))
(DTypeSig true "qualTermLabels" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "qualTermLabels" ((PVar "ps")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPIn" (PVar "l") PWild PWild) () (EListLit (EVar "l"))) (arm PWild () (EListLit))))) (EVar "ps")))
(DTypeSig true "unlabelledTerm" (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))
(DFunDef false "unlabelledTerm" ((PCon "EPIn" PWild PWild (PVar "s"))) (EApp (EVar "EPLit") (EVar "s")))
(DFunDef false "unlabelledTerm" ((PVar "p")) (EVar "p"))
(DTypeSig false "kindAnnArg" (TyFun (TyCon "KindAnn") (TyCon "String")))
(DFunDef false "kindAnnArg" ((PAs "k" (PCon "KindArrow" PWild PWild))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")"))))
(DFunDef false "kindAnnArg" ((PVar "k")) (EApp (EVar "kindAnnSource") (EVar "k")))
(DTypeSig true "tyParamSource" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "String"))))
(DFunDef false "tyParamSource" ((PVar "p") (PCon "None")) (EVar "p"))
(DFunDef false "tyParamSource" ((PVar "p") (PCon "Some" (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")"))))
(DTypeSig true "tyParamSources" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tyParamSources" ((PList) PWild) (EListLit))
(DFunDef false "tyParamSources" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EBinOp "::" (EApp (EApp (EVar "tyParamSource") (EVar "p")) (EVar "k")) (EApp (EApp (EVar "tyParamSources") (EVar "ps")) (EVar "ks"))))
(DFunDef false "tyParamSources" ((PCons (PVar "p") (PVar "ps")) (PList)) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "tyParamSources") (EVar "ps")) (EListLit))))
(DTypeSig true "orElseLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "orElseLoc" ((PCon "Some" (PVar "l")) PWild) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "orElseLoc" ((PCon "None") (PVar "fallback")) (EVar "fallback"))
(DTypeSig true "mapRowAtomLocs" (TyFun (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mapRowAtomLocs" ((PVar "f") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EVar "map") (ELam ((PVar "atom")) (ERecordUpdate (EVar "atom") ((fa "eatLoc" (EApp (EVar "f") (EVar "atom"))))))) (EVar "atoms"))) (EVar "tails")) (EVar "t")))
(DFunDef false "mapRowAtomLocs" ((PVar "f") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EVar "map") (ELam ((PVar "atom")) (ERecordUpdate (EVar "atom") ((fa "eatLoc" (EApp (EVar "f") (EVar "atom"))))))) (EVar "atoms"))) (EVar "tails")) (EVar "l")))
(DFunDef false "mapRowAtomLocs" (PWild (PAs "t" (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyAuth" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyConstrained" PWild PWild)))) (EVar "t"))
(DTypeSig true "locateTyAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "locateTyAt" ((PCon "None") (PVar "ty")) (EVar "ty"))
(DFunDef false "locateTyAt" ((PVar "loc") (PVar "ty")) (EBlock (DoLet false true (PVar "fill") (ELam ((PVar "own")) (EApp (EApp (EVar "orElseLoc") (EVar "own")) (EVar "loc")))) (DoLet false true (PVar "located") (ELam ((PVar "t")) (EApp (EApp (EVar "mapRowAtomLocs") (ELam ((PVar "atom")) (EApp (EVar "fill") (EFieldAccess (EVar "atom") "eatLoc")))) (EApp (EApp (EVar "tyWithLoc") (EVar "fill")) (EVar "t"))))) (DoExpr (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EVar "located") (EVar "t")) (EVar "True")))) (EVar "ty"))))))
(DTypeSig true "tyWithLoc" (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "tyWithLoc" ((PVar "f") (PAs "t" (PRec "TyCon" ((rf "tyConLoc" (PVar "loc"))) false))) (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConLoc" (EApp (EVar "f") (EVar "loc"))))))
(DFunDef false "tyWithLoc" ((PVar "f") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyRow") (EVar "atoms")) (EVar "tails")) (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "tyWithLoc" ((PVar "f") (PCon "TyAuth" (PVar "p") (PVar "loc"))) (EApp (EApp (EVar "TyAuth") (EVar "p")) (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "tyWithLoc" ((PVar "f") (PCon "TyQual" (PVar "t") (PVar "names") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "names")) (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "tyWithLoc" (PWild (PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyConstrained" PWild PWild)))) (EVar "t"))
(DTypeSig true "constraintTakesSlot" (TyFun (TyCon "Constraint") (TyCon "Bool")))
(DFunDef false "constraintTakesSlot" ((PVar "c")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "c") "constraintArgs"))))
(DTypeSig true "methodLevelConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "methodLevelConstraints" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "constraintTakesSlot")) (EVar "cs")) (EApp (EVar "methodLevelConstraints") (EVar "t"))))
(DFunDef false "methodLevelConstraints" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodLevelConstraints") (EVar "t")))
(DFunDef false "methodLevelConstraints" (PWild) (EListLit))
(DTypeSig true "firstTyLoc" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstTyLoc" ((PRec "TyCon" ((rf "tyConLoc" (PVar "loc"))) false)) (EVar "loc"))
(DFunDef false "firstTyLoc" ((PCon "TyVar" PWild)) (EVar "None"))
(DFunDef false "firstTyLoc" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "f"))) (EApp (EVar "firstTyLoc") (EVar "x"))))
(DFunDef false "firstTyLoc" ((PCon "TyFun" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "f"))) (EApp (EVar "firstTyLoc") (EVar "x"))))
(DFunDef false "firstTyLoc" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "firstTyLocList") (EVar "ts")))
(DFunDef false "firstTyLoc" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EApp (EApp (EVar "firstTyLocBy") (ELam ((PVar "atom")) (EFieldAccess (EVar "atom") "eatLoc"))) (EVar "atoms"))))
(DFunDef false "firstTyLoc" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "firstTyLoc") (EVar "t")))
(DFunDef false "firstTyLoc" ((PCon "TyQual" (PVar "t") PWild (PVar "l"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "l")))
(DFunDef false "firstTyLoc" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "firstTyLoc") (EVar "t")))
(DFunDef false "firstTyLoc" ((PCon "TyRow" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "firstTyLoc" ((PCon "TyAuth" PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "firstTyLocList" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstTyLocList" () (EApp (EVar "firstTyLocBy") (EVar "firstTyLoc")))
(DTypeSig false "firstTyLocBy" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "firstTyLocBy" (PWild (PList)) (EVar "None"))
(DFunDef false "firstTyLocBy" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EVar "firstTyLocBy") (EVar "f")) (EVar "rest"))))
(DData Public "Route" () ((variant "RNone" (ConPos)) (variant "RKey" (ConPos (TyCon "RouteId") (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))) (variant "RDict" (ConPos (TyCon "String"))) (variant "RDictFwd" (ConPos (TyCon "String"))) (variant "RScalar" (ConPos (TyCon "String"))) (variant "RProj" (ConPos (TyCon "Route") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DData Public "RouteId" () ((variant "RouteId" (ConPos (TyCon "String")))) ())
(DTypeSig true "fixedWidthMask" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "fixedWidthMask" ((PLit (LString "U8"))) (EApp (EVar "Some") (ELit (LInt 255))))
(DFunDef false "fixedWidthMask" ((PLit (LString "U16"))) (EApp (EVar "Some") (ELit (LInt 65535))))
(DFunDef false "fixedWidthMask" ((PLit (LString "U32"))) (EApp (EVar "Some") (ELit (LInt 4294967295))))
(DFunDef false "fixedWidthMask" (PWild) (EVar "None"))
(DTypeSig true "isFixedWidthHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isFixedWidthHead" ((PVar "h")) (EApp (EVar "isSome") (EApp (EVar "fixedWidthMask") (EVar "h"))))
(DTypeSig true "negateLiteral" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "negateLiteral" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "intMinBound")) (EVar "n") (EBinOp "-" (ELit (LInt 0)) (EVar "n"))))
(DTypeSig true "isU64Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isU64Head" ((PVar "h")) (EBinOp "==" (EVar "h") (ELit (LString "U64"))))
(DTypeSig true "isUnsignedHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUnsignedHead" ((PVar "h")) (EBinOp "||" (EApp (EVar "isFixedWidthHead") (EVar "h")) (EApp (EVar "isU64Head") (EVar "h"))))
(DTypeSig true "isI32Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isI32Head" ((PVar "h")) (EBinOp "==" (EVar "h") (ELit (LString "I32"))))
(DTypeSig true "isI64Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isI64Head" ((PVar "h")) (EBinOp "==" (EVar "h") (ELit (LString "I64"))))
(DTypeSig true "isBoxed64Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBoxed64Head" ((PVar "h")) (EBinOp "||" (EApp (EVar "isU64Head") (EVar "h")) (EApp (EVar "isI64Head") (EVar "h"))))
(DTypeSig true "isTaggedFixedHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTaggedFixedHead" ((PVar "h")) (EBinOp "||" (EApp (EVar "isFixedWidthHead") (EVar "h")) (EApp (EVar "isI32Head") (EVar "h"))))
(DTypeSig true "isFixedIntHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isFixedIntHead" ((PVar "h")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUnsignedHead") (EVar "h")) (EApp (EVar "isI32Head") (EVar "h"))) (EApp (EVar "isI64Head") (EVar "h"))))
(DTypeSig true "taggedFixedRange" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "taggedFixedRange" ((PLit (LString "I32"))) (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 2147483648))) (ELit (LInt 2147483647)))))
(DFunDef false "taggedFixedRange" ((PVar "h")) (EApp (EApp (EVar "map") (ELam ((PVar "mask")) (ETuple (ELit (LInt 0)) (EVar "mask")))) (EApp (EVar "fixedWidthMask") (EVar "h"))))
(DTypeSig true "intMinLiteralMsg" (TyCon "String"))
(DFunDef false "intMinLiteralMsg" () (ELit (LString "integer literal too large for Int (max 4611686018427387903)")))
(DTypeSig true "intMinLiteralHelp" (TyCon "String"))
(DFunDef false "intMinLiteralHelp" () (ELit (LString "`Int` is 63-bit, spanning [-4611686018427387904, 4611686018427387903]; 4611686018427387904 fits only as the negative -4611686018427387904, so write it with its `-`")))
(DData Public "EvId" () ((variant "EvId" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "unminted" (TyCon "EvId"))
(DFunDef false "unminted" () (EApp (EApp (EVar "EvId") (ELit (LString ""))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "isUnminted" (TyFun (TyCon "EvId") (TyCon "Bool")))
(DFunDef false "isUnminted" ((PCon "EvId" PWild (PVar "n"))) (EBinOp "<" (EVar "n") (ELit (LInt 0))))
(DData Public "OpPlace" () ((variant "OpPlace" (ConPos (TyCon "Loc") (TyCon "EvId")))) ())
(DTypeSig true "unwrittenOp" (TyCon "OpPlace"))
(DFunDef false "unwrittenOp" () (EApp (EApp (EVar "OpPlace") (EVar "noDeclLoc")) (EVar "unminted")))
(DData Public "BinderId" () ((variant "BinderId" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "BinderId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BinderId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "BinderId" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "BinderId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "BinderId" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "BinderId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "NameRef" () ((variant "Local" (ConPos (TyCon "BinderId"))) (variant "Global" (ConPos (TyCon "Ident")))) ())
(DImpl true "Eq" ((TyCon "NameRef")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Local" (PVar "$der$a0")) (PCon "Local" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Global" (PVar "$der$a0")) (PCon "Global" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameRef")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Local" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Local ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Global" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Global ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "noBinderId" (TyCon "BinderId"))
(DFunDef false "noBinderId" () (EApp (EApp (EVar "BinderId") (ELit (LString ""))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DData Public "EvVal" () ((variant "EvOne" (ConPos (TyCon "Route"))) (variant "EvMany" (ConPos (TyApp (TyCon "List") (TyCon "Route")))) (variant "EvMethod" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))) (variant "EvLit" (ConPos (TyApp (TyCon "Option") (TyCon "Float")) (TyCon "Route"))) (variant "EvHead" (ConPos (TyCon "String")))) ())
(DData Public "EvEntry" () ((variant "EvEntry" (ConPos (TyCon "EvId") (TyCon "EvVal")))) ())
(DTypeAlias true "EvTable" () (TyApp (TyCon "List") (TyCon "EvEntry")))
(DData Public "Addr" () ((variant "ALocal" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "AGlobal" (ConPos))) ())
(DData Public "Pat" () ((variant "PVar" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId"))) (variant "PWild" (ConPos)) (variant "PLit" (ConPos (TyCon "Lit"))) (variant "PCon" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PCons" (ConPos (TyCon "Pat") (TyCon "Pat"))) (variant "PTuple" (ConPos (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PList" (ConPos (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PAs" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId") (TyCon "Pat"))) (variant "POr" (ConPos (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PRng" (ConPos (TyCon "Lit") (TyCon "Lit") (TyCon "Bool"))) (variant "PRec" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool"))) (variant "PAnn" (ConPos (TyCon "Pat") (TyCon "Ty"))) (variant "PLoc" (ConPos (TyCon "Loc") (TyCon "Pat")))) ())
(DData Public "RecPatField" () ((variant "RecPatField" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Pat"))))) ())
(DData Public "Guard" () ((variant "GBool" (ConPos (TyCon "Expr"))) (variant "GBind" (ConPos (TyCon "Pat") (TyCon "Expr")))) ())
(DData Public "Arm" () ((variant "Arm" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Expr")))) ())
(DData Public "DoStmt" () ((variant "DoExpr" (ConPos (TyCon "Expr"))) (variant "DoBind" (ConPos (TyCon "Pat") (TyCon "Expr"))) (variant "DoLet" (ConPos (TyCon "Bool") (TyCon "Bool") (TyCon "Pat") (TyCon "Expr") (TyCon "Loc"))) (variant "DoAssign" (ConPos (TyCon "String") (TyCon "Expr")))) ())
(DData Public "InterpPart" () ((variant "InterpStr" (ConPos (TyCon "String"))) (variant "InterpExpr" (ConPos (TyCon "Expr")))) ())
(DData Public "GuardArm" () ((variant "GuardArm" (ConPos (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Expr")))) ())
(DData Public "FieldAssign" () ((variant "FieldAssign" (ConPos (TyCon "String") (TyCon "Expr")))) ())
(DData Public "Section" () ((variant "SecBare" (ConPos (TyCon "String") (TyCon "Loc"))) (variant "SecRight" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "Loc"))) (variant "SecLeft" (ConPos (TyCon "Expr") (TyCon "String") (TyCon "Loc")))) ())
(DData Public "FunClause" () ((variant "FunClause" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) ())
(DData Public "LetBind" () ((variant "LetBind" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Loc") (TyCon "BinderId")))) ())
(DData Public "Expr" () ((variant "ELit" (ConPos (TyCon "Lit"))) (variant "EVar" (ConPos (TyCon "String"))) (variant "EApp" (ConPos (TyCon "Expr") (TyCon "Expr"))) (variant "ELam" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (variant "ELet" (ConPos (TyCon "Loc") (TyCon "Bool") (TyCon "Pat") (TyCon "Expr") (TyCon "Expr"))) (variant "EMatch" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Arm")))) (variant "EIf" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Expr"))) (variant "EBinOp" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "Expr") (TyCon "OpPlace"))) (variant "EUnOp" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "OpPlace"))) (variant "EInfix" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "Expr"))) (variant "EFieldAccess" (ConPos (TyCon "Expr") (TyCon "String") (TyCon "EvId"))) (variant "ETuple" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EListLit" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EArrayLit" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "ERangeList" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Bool"))) (variant "ERangeArray" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Bool"))) (variant "ESlice" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Expr") (TyCon "Bool"))) (variant "ELetGroup" (ConPos (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Expr"))) (variant "ESection" (ConPos (TyCon "Section"))) (variant "EIndex" (ConPos (TyCon "Expr") (TyCon "Expr"))) (variant "EAnnot" (ConPos (TyCon "Expr") (TyCon "Ty"))) (variant "EHeadAnnot" (ConPos (TyCon "Expr") (TyCon "Ty"))) (variant "EBlock" (ConPos (TyApp (TyCon "List") (TyCon "DoStmt")))) (variant "EDo" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "DoStmt")))) (variant "EStringInterp" (ConPos (TyApp (TyCon "List") (TyCon "InterpPart")))) (variant "EGuards" (ConPos (TyApp (TyCon "List") (TyCon "GuardArm")))) (variant "ERecordCreate" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyApp (TyCon "List") (TyCon "FieldAssign")))) (variant "ERecordUpdate" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "EvId"))) (variant "EVariantUpdate" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyCon "Expr") (TyApp (TyCon "List") (TyCon "FieldAssign")))) (variant "EMapLit" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))))) (variant "ESetLit" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EAsPat" (ConPos (TyCon "String") (TyCon "Expr"))) (variant "EOrPat" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EMethodRef" (ConPos (TyCon "String"))) (variant "EDictApp" (ConPos (TyCon "String"))) (variant "EVarAt" (ConPos (TyCon "String") (TyCon "Addr"))) (variant "ERef" (ConPos (TyCon "String") (TyCon "NameRef"))) (variant "EMethodAt" (ConPos (TyCon "String") (TyCon "NameRef") (TyCon "EvId"))) (variant "EDictAt" (ConPos (TyCon "String") (TyCon "NameRef") (TyCon "EvId"))) (variant "ELoc" (ConPos (TyCon "Loc") (TyCon "Expr"))) (variant "EDoOrigin" (ConPos (TyCon "Loc") (TyCon "Expr"))) (variant "ENumLit" (ConPos (TyCon "Int") (TyCon "EvId") (TyCon "String"))) (variant "EWideLit" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "EvId") (TyCon "String")))) ())
(DData Public "UseMember" () ((variant "UseMember" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DData Public "UsePath" () ((variant "UseName" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "UseGroup" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "UseMember")))) (variant "UseWild" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "UseAlias" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) ())
(DTypeSig true "useMemberOrigin" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "useMemberOrigin" ((PCon "UseMember" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "useMemberAlias" (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "useMemberAlias" ((PCon "UseMember" PWild PWild PWild (PVar "alias"))) (EVar "alias"))
(DTypeSig true "useMemberLoc" (TyFun (TyCon "UseMember") (TyCon "Loc")))
(DFunDef false "useMemberLoc" ((PCon "UseMember" PWild PWild (PVar "loc") PWild)) (EVar "loc"))
(DTypeSig true "useMemberLocal" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "useMemberLocal" ((PCon "UseMember" (PVar "n") PWild PWild (PVar "alias"))) (EApp (EApp (EVar "optionOr") (EVar "n")) (EVar "alias")))
(DTypeSig true "qualifiedLocal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifiedLocal" ((PVar "alias") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "preludeAlias" (TyCon "String"))
(DFunDef false "preludeAlias" () (ELit (LString "$core")))
(DTypeSig true "guardMissName" (TyCon "String"))
(DFunDef false "guardMissName" () (ELit (LString "$guard$miss")))
(DTypeSig true "guardMiss" (TyCon "Pat"))
(DFunDef false "guardMiss" () (EApp (EApp (EApp (EVar "PVar") (EVar "guardMissName")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))
(DTypeSig true "preludeQualified" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeQualified" ((PVar "n")) (EApp (EApp (EVar "qualifiedLocal") (EVar "preludeAlias")) (EVar "n")))
(DTypeSig true "isPreludeSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPreludeSpelling" ((PVar "name") (PVar "spelling")) (EBinOp "||" (EBinOp "==" (EVar "spelling") (EVar "name")) (EBinOp "==" (EVar "spelling") (EApp (EVar "preludeQualified") (EVar "name")))))
(DData Public "PropParam" () ((variant "PropParam" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId") (TyCon "Ty")))) ())
(DData Public "MethodDefault" () ((variant "MethodDefault" (ConPos (TyApp (TyCon "List") (TyCon "FunClause"))))) ())
(DData Public "IfaceMethod" () ((variant "IfaceMethod" (ConPos (TyCon "String") (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "Super" () ((variant "Super" (ConNamed (field "superHead" (TyCon "String")) (field "superParams" (TyApp (TyCon "List") (TyCon "String"))) (field "superOrigin" (TyCon "TyConOrigin")) (field "superLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "Require" () ((variant "Require" (ConNamed (field "requireHead" (TyCon "String")) (field "requireArgs" (TyApp (TyCon "List") (TyCon "Ty"))) (field "requireOrigin" (TyCon "TyConOrigin")) (field "requireLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "superUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Super")))))
(DFunDef false "superUnresolved" ((PVar "iface") (PVar "params") (PVar "loc")) (ERecordCreate "Super" ((fa "superHead" (EVar "iface")) (fa "superParams" (EVar "params")) (fa "superOrigin" (EVar "OriginUnresolved")) (fa "superLoc" (EVar "loc")))))
(DTypeSig true "requireUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Require")))))
(DFunDef false "requireUnresolved" ((PVar "iface") (PVar "args") (PVar "loc")) (ERecordCreate "Require" ((fa "requireHead" (EVar "iface")) (fa "requireArgs" (EVar "args")) (fa "requireOrigin" (EVar "OriginUnresolved")) (fa "requireLoc" (EVar "loc")))))
(DData Public "ImplMethod" () ((variant "ImplMethod" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) ())
(DData Public "DataVis" () ((variant "VisPrivate" (ConPos)) (variant "VisAbstract" (ConPos)) (variant "VisPublic" (ConPos))) ())
(DData Public "Field" () ((variant "Field" (ConPos (TyCon "String") (TyCon "Ty")))) ())
(DData Public "ConPayload" () ((variant "ConPos" (ConPos (TyApp (TyCon "List") (TyCon "Ty")))) (variant "ConNamed" (ConPos (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Bool")))) ())
(DData Public "Variant" () ((variant "Variant" (ConPos (TyCon "String") (TyCon "ConPayload")))) ())
(DData Public "Attr" () ((variant "AttrDeprecated" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "AttrInline" (ConPos)) (variant "AttrMustUse" (ConPos)) (variant "AttrNoInline" (ConPos))) ())
(DData Public "ImplSource" () ((variant "WrittenImpl" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DerivedImpl" (ConPos (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DImpl true "Eq" ((TyCon "ImplSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WrittenImpl" (PVar "$der$a0")) (PCon "WrittenImpl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DerivedImpl" (PVar "$der$a0")) (PCon "DerivedImpl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "implIfaceLoc" (TyFun (TyCon "ImplSource") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "implIfaceLoc" ((PCon "WrittenImpl" (PVar "loc"))) (EVar "loc"))
(DFunDef false "implIfaceLoc" ((PCon "DerivedImpl" PWild)) (EVar "None"))
(DData Public "DeriveRef" () ((variant "DeriveRef" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "deriveRefName" (TyFun (TyCon "DeriveRef") (TyCon "String")))
(DFunDef false "deriveRefName" ((PCon "DeriveRef" (PVar "n") PWild)) (EVar "n"))
(DData Public "ExternDecl" () ((variant "ExternDecl" (ConNamed (field "edPub" (TyCon "Bool")) (field "edName" (TyCon "String")) (field "edTy" (TyCon "Ty")) (field "edLoc" (TyCon "Loc")) (field "edBinds" (TyApp (TyCon "List") (TyCon "ExternBind")))))) ())
(DData Public "ExternBind" () ((variant "ExternBind" (ConNamed (field "ebHost" (TyCon "String")) (field "ebSymbol" (TyCon "String")) (field "ebLoc" (TyCon "Loc"))))) ())
(DTypeSig true "declaredRecordFieldOrders" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declaredRecordFieldOrders" ((PVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "recordFieldOrders")) (EVar "decls")))
(DTypeSig false "recordFieldOrders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recordFieldOrders" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EVar "flatMap") (EVar "variantFieldOrder")) (EVar "variants")))
(DFunDef false "recordFieldOrders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "recordFieldOrders") (EVar "d")))
(DFunDef false "recordFieldOrders" (PWild) (EListLit))
(DTypeSig true "variantFieldOrder" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "variantFieldOrder" ((PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fs") PWild))) (EListLit (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "fieldName")) (EVar "fs")))))
(DFunDef false "variantFieldOrder" (PWild) (EListLit))
(DTypeSig true "externDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ExternDecl"))))
(DFunDef false "externDecls" ((PList)) (EListLit))
(DFunDef false "externDecls" ((PCons (PCon "DExtern" (PVar "d")) (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EVar "externDecls") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "externDecls") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDecls") (EVar "rest")))
(DTypeSig true "externBindings" (TyFun (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "ExternBind"))))
(DFunDef false "externBindings" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "edBinds") (arm (PList) () (EListLit (ERecordCreate "ExternBind" ((fa "ebHost" (ELit (LString "c"))) (fa "ebSymbol" (EFieldAccess (EVar "d") "edName")) (fa "ebLoc" (EFieldAccess (EVar "d") "edLoc")))))) (arm (PVar "bs") () (EVar "bs"))))
(DTypeSig true "hostSymbol" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "hostSymbol" (PWild (PList)) (EVar "None"))
(DFunDef false "hostSymbol" ((PVar "host") (PCons (PTuple (PVar "h") (PVar "sym")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "h") (EVar "host")) (EApp (EVar "Some") (EVar "sym")) (EIf (EVar "otherwise") (EApp (EApp (EVar "hostSymbol") (EVar "host")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "hostRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "hostRows" (PWild (PList)) (EListLit))
(DFunDef false "hostRows" ((PVar "host") (PCons (PTuple (PVar "n") (PTuple (PVar "binds") (PVar "sig"))) (PVar "rest"))) (EMatch (EApp (EApp (EVar "hostSymbol") (EVar "host")) (EVar "binds")) (arm (PCon "Some" (PVar "sym")) () (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "sym") (EVar "sig"))) (EApp (EApp (EVar "hostRows") (EVar "host")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "hostRows") (EVar "host")) (EVar "rest")))))
(DData Public "Decl" () ((variant "DTypeSig" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "Ty") (TyCon "Loc"))) (variant "DExtern" (ConPos (TyCon "ExternDecl"))) (variant "DFunDef" (ConPos (TyCon "Bool") (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc") (TyCon "BinderId"))) (variant "DData" (ConNamed (field "dataVis" (TyCon "DataVis")) (field "dataName" (TyCon "String")) (field "dataParams" (TyApp (TyCon "List") (TyCon "String"))) (field "dataParamKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "dataCtors" (TyApp (TyCon "List") (TyCon "Variant"))) (field "dataCtorBinders" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))) (field "dataDerives" (TyApp (TyCon "List") (TyCon "DeriveRef"))) (field "dataOrigin" (TyCon "TyConOrigin")) (field "dataExtern" (TyCon "Bool")) (field "dataNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "dataCtorLocs" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc")))))) (variant "DUse" (ConPos (TyCon "Bool") (TyCon "UsePath") (TyCon "Loc"))) (variant "DEffect" (ConPos (TyCon "Bool") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DProp" (ConPos (TyCon "Bool") (TyCon "String") (TyApp (TyCon "List") (TyCon "PropParam")) (TyCon "Loc") (TyCon "Expr"))) (variant "DTest" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "Loc") (TyCon "Expr"))) (variant "DInterface" (ConNamed (field "pub" (TyCon "Bool")) (field "def" (TyCon "Bool")) (field "name" (TyCon "String")) (field "typarams" (TyApp (TyCon "List") (TyCon "String"))) (field "typaramKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "supers" (TyApp (TyCon "List") (TyCon "Super"))) (field "methods" (TyApp (TyCon "List") (TyCon "IfaceMethod"))) (field "ifaceOrigin" (TyCon "TyConOrigin")) (field "ifaceNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))))) (variant "DImpl" (ConNamed (field "pub" (TyCon "Bool")) (field "iface" (TyCon "String")) (field "tys" (TyApp (TyCon "List") (TyCon "Ty"))) (field "reqs" (TyApp (TyCon "List") (TyCon "Require"))) (field "methods" (TyApp (TyCon "List") (TyCon "ImplMethod"))) (field "implOrigin" (TyCon "TyConOrigin")) (field "implSource" (TyCon "ImplSource")))) (variant "DTypeAlias" (ConNamed (field "tyAliasPub" (TyCon "Bool")) (field "tyAliasName" (TyCon "String")) (field "tyAliasParams" (TyApp (TyCon "List") (TyCon "String"))) (field "tyAliasParamKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "tyAliasRhs" (TyCon "Ty")) (field "tyAliasOrigin" (TyCon "TyConOrigin")) (field "tyAliasNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))))) (variant "DNewtype" (ConNamed (field "newtypePub" (TyCon "Bool")) (field "newtypeName" (TyCon "String")) (field "newtypeParams" (TyApp (TyCon "List") (TyCon "String"))) (field "newtypeParamKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "newtypeCtor" (TyCon "String")) (field "newtypeCtorBinders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (field "newtypeFieldTy" (TyCon "Ty")) (field "newtypeDerives" (TyApp (TyCon "List") (TyCon "DeriveRef"))) (field "newtypeOrigin" (TyCon "TyConOrigin")) (field "newtypeNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))))) (variant "DLetGroup" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LetBind")))) (variant "DAttrib" (ConPos (TyApp (TyCon "List") (TyCon "Attr")) (TyCon "Decl")))) ())
(DTypeSig true "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bareDecl") (EVar "d")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig true "declAttrs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Attr"))))
(DFunDef false "declAttrs" ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EBinOp "++" (EVar "attrs") (EApp (EVar "declAttrs") (EVar "d"))))
(DFunDef false "declAttrs" (PWild) (EListLit))
(DTypeSig true "injectIntoLast" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "injectIntoLast" (PWild (PList)) (EListLit))
(DFunDef false "injectIntoLast" ((PVar "extra") (PList (PTuple (PVar "mid") (PVar "decls")))) (EListLit (ETuple (EVar "mid") (EBinOp "++" (EVar "decls") (EVar "extra")))))
(DFunDef false "injectIntoLast" ((PVar "extra") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "injectIntoLast") (EVar "extra")) (EVar "rest"))))
(DTypeSig true "dDataUnresolved" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Decl")))))))))
(DFunDef false "dDataUnresolved" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives")) (ERecordCreate "DData" ((fa "dataVis" (EVar "vis")) (fa "dataName" (EVar "n")) (fa "dataParams" (EVar "params")) (fa "dataParamKinds" (EVar "kinds")) (fa "dataCtors" (EVar "variants")) (fa "dataCtorBinders" (EVar "binders")) (fa "dataDerives" (EVar "derives")) (fa "dataOrigin" (EVar "OriginUnresolved")) (fa "dataExtern" (EVar "False")) (fa "dataNameLoc" (EVar "None")) (fa "dataCtorLocs" (EListLit)))))
(DTypeSig true "externDataUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Decl"))))))
(DFunDef false "externDataUnresolved" ((PVar "pub") (PVar "n") (PVar "params") (PVar "kinds")) (ERecordCreate "DData" ((fa "dataVis" (EIf (EVar "pub") (EVar "VisAbstract") (EVar "VisPrivate"))) (fa "dataName" (EVar "n")) (fa "dataParams" (EVar "params")) (fa "dataParamKinds" (EVar "kinds")) (fa "dataCtors" (EListLit)) (fa "dataCtorBinders" (EListLit)) (fa "dataDerives" (EListLit)) (fa "dataOrigin" (EVar "OriginUnresolved")) (fa "dataExtern" (EVar "True")) (fa "dataNameLoc" (EVar "None")) (fa "dataCtorLocs" (EListLit)))))
(DTypeSig true "dTypeAliasUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "Ty") (TyCon "Decl")))))))
(DFunDef false "dTypeAliasUnresolved" ((PVar "pub") (PVar "n") (PVar "params") (PVar "kinds") (PVar "rhs")) (ERecordCreate "DTypeAlias" ((fa "tyAliasPub" (EVar "pub")) (fa "tyAliasName" (EVar "n")) (fa "tyAliasParams" (EVar "params")) (fa "tyAliasParamKinds" (EVar "kinds")) (fa "tyAliasRhs" (EVar "rhs")) (fa "tyAliasOrigin" (EVar "OriginUnresolved")) (fa "tyAliasNameLoc" (EVar "None")))))
(DTypeSig true "dInterfaceUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Decl")))))))))
(DFunDef false "dInterfaceUnresolved" ((PVar "pub") (PVar "isDefault") (PVar "n") (PVar "typarams") (PVar "kinds") (PVar "supers") (PVar "methods")) (ERecordCreate "DInterface" ((fa "pub" (EVar "pub")) (fa "def" (EVar "isDefault")) (fa "name" (EVar "n")) (fa "typarams" (EVar "typarams")) (fa "typaramKinds" (EVar "kinds")) (fa "supers" (EVar "supers")) (fa "methods" (EVar "methods")) (fa "ifaceOrigin" (EVar "OriginUnresolved")) (fa "ifaceNameLoc" (EVar "None")))))
(DTypeSig true "dImplUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Decl")))))))
(DFunDef false "dImplUnresolved" ((PVar "pub") (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "methods")) (ERecordCreate "DImpl" ((fa "pub" (EVar "pub")) (fa "iface" (EVar "iface")) (fa "tys" (EVar "tys")) (fa "reqs" (EVar "reqs")) (fa "methods" (EVar "methods")) (fa "implOrigin" (EVar "OriginUnresolved")) (fa "implSource" (EApp (EVar "WrittenImpl") (EVar "None"))))))
(DTypeSig true "dNewtypeUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Decl"))))))))))
(DFunDef false "dNewtypeUnresolved" ((PVar "pub") (PVar "n") (PVar "params") (PVar "kinds") (PVar "con") (PVar "binders") (PVar "fty") (PVar "derives")) (ERecordCreate "DNewtype" ((fa "newtypePub" (EVar "pub")) (fa "newtypeName" (EVar "n")) (fa "newtypeParams" (EVar "params")) (fa "newtypeParamKinds" (EVar "kinds")) (fa "newtypeCtor" (EVar "con")) (fa "newtypeCtorBinders" (EVar "binders")) (fa "newtypeFieldTy" (EVar "fty")) (fa "newtypeDerives" (EVar "derives")) (fa "newtypeOrigin" (EVar "OriginUnresolved")) (fa "newtypeNameLoc" (EVar "None")))))
(DTypeSig true "setDeclNameLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DNewtype" ((rf "newtypeName" PWild)) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild)) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "ifaceNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "implSource" (EApp (EVar "WrittenImpl") (EApp (EVar "Some") (EVar "l")))))))
(DFunDef false "setDeclNameLoc" (PWild (PVar "d")) (EVar "d"))
(DTypeSig true "setDataCtorLocs" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "setDataCtorLocs" ((PVar "locs") (PAs "d" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtorLocs" (EVar "locs")))))
(DFunDef false "setDataCtorLocs" (PWild (PVar "d")) (EVar "d"))
(DTypeSig true "declNameLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "declNameLoc" ((PRec "DData" ((rf "dataNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PRec "DNewtype" ((rf "newtypeNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PRec "DTypeAlias" ((rf "tyAliasNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PRec "DInterface" ((rf "ifaceNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PCon "DEffect" PWild PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "declNameLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declNameLoc") (EVar "d")))
(DFunDef false "declNameLoc" (PWild) (EVar "None"))
(DTypeSig true "mapTyFull" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "mapTyFull" ((PVar "f") (PVar "ty")) (EBlock (DoLet false false (PTuple (PVar "ty1") (PVar "c1")) (EApp (EApp (EVar "mapTyKids") (EVar "f")) (EVar "ty"))) (DoLet false false (PTuple (PVar "ty2") (PVar "c2")) (EApp (EVar "f") (EVar "ty1"))) (DoExpr (ETuple (EVar "ty2") (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapTyKids" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "mapTyKids" (PWild (PAs "t" (PRec "TyCon" ((rf "tyConName" PWild)) false))) (ETuple (EVar "t") (EVar "False")))
(DFunDef false "mapTyKids" (PWild (PCon "TyVar" (PVar "n"))) (ETuple (EApp (EVar "TyVar") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "TyApp") (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyTuple" (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "ts2") (PVar "c")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "ts2")) (EVar "c")))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tail")) (EVar "t2")) (EVar "c")))))
(DFunDef false "mapTyKids" (PWild (PCon "TyRow" (PVar "es") (PVar "tail") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "tail")) (EVar "l")) (EVar "False")))
(DFunDef false "mapTyKids" (PWild (PCon "TyAuth" (PVar "p") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "l")) (EVar "False")))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t2")) (EVar "d")) (EVar "c")))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t2")) (EVar "ns")) (EVar "l")) (EVar "c")))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "cs2") (PVar "cc")) (EApp (EApp (EVar "mapConstraintsB") (EVar "f")) (EVar "cs"))) (DoLet false false (PTuple (PVar "t2") (PVar "ct")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "TyConstrained") (EVar "cs2")) (EVar "t2")) (EBinOp "||" (EVar "cc") (EVar "ct"))))))
(DTypeSig false "mapTyListB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))
(DFunDef false "mapTyListB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapTyListB" ((PVar "f") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "ts2") (PVar "c2")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "ts"))) (DoExpr (ETuple (EBinOp "::" (EVar "t2") (EVar "ts2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapConstraintsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyTuple (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Bool")))))
(DFunDef false "mapConstraintsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapConstraintsB" ((PVar "f") (PCons (PAs "c" (PRec "Constraint" ((rf "constraintArgs" (PVar "tys"))) false)) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c1")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapConstraintsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintArgs" (EVar "tys2")))) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapTyInDecl" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") (PVar "site"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "pub")) (EVar "n")) (EVar "t2")) (EVar "site")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DExtern" (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EFieldAccess (EVar "d") "edTy"))) (DoExpr (ETuple (EApp (EVar "DExtern") (ERecordUpdate (EVar "d") ((fa "edTy" (EVar "t2"))))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") (PVar "bid"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "e2")) (EVar "site")) (EVar "bid")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DData" ((rf "dataCtors" None)) false))) (EBlock (DoLet false false (PTuple (PVar "vs2") (PVar "c")) (EApp (EApp (EVar "mapVariantsB") (EVar "f")) (EVar "dataCtors"))) (DoExpr (ETuple (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EVar "vs2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" (PWild (PCon "DUse" (PVar "pub") (PVar "path") (PVar "loc"))) (ETuple (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EVar "path")) (EVar "loc")) (EVar "False")))
(DFunDef false "mapTyInDecl" (PWild (PCon "DEffect" (PVar "pub") (PVar "n") (PVar "dom") (PVar "axes") (PVar "o") (PVar "l"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "pub")) (EVar "n")) (EVar "dom")) (EVar "axes")) (EVar "o")) (EVar "l")) (EVar "False")))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DProp" (PVar "pub") (PVar "n") (PVar "params") (PVar "loc") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "params2") (PVar "c1")) (EApp (EApp (EVar "mapPropParamsB") (EVar "f")) (EVar "params"))) (DoLet false false (PTuple (PVar "body2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "body"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "n")) (EVar "params2")) (EVar "loc")) (EVar "body2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DTest" (PVar "pub") (PVar "n") (PVar "loc") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "b2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "body"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "n")) (EVar "loc")) (EVar "b2")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild) (rf "methods" None)) false))) (EBlock (DoLet false false (PTuple (PVar "ms2") (PVar "c")) (EApp (EApp (EVar "mapIfaceMethodsB") (EVar "f")) (EVar "methods"))) (DoExpr (ETuple (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EVar "ms2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DImpl" ((rf "tys" None) (rf "reqs" None) (rf "methods" None)) false))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c1")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoLet false false (PTuple (PVar "reqs2") (PVar "c2")) (EApp (EApp (EVar "mapRequiresB") (EVar "f")) (EVar "reqs"))) (DoLet false false (PTuple (PVar "ms2") (PVar "c3")) (EApp (EApp (EVar "mapImplMethodsB") (EVar "f")) (EVar "methods"))) (DoExpr (ETuple (EVariantUpdate "DImpl" (EVar "d") ((fa "tys" (EVar "tys2")) (fa "reqs" (EVar "reqs2")) (fa "methods" (EVar "ms2")))) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasRhs" None)) false))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "tyAliasRhs"))) (DoExpr (ETuple (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasRhs" (EVar "t2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DNewtype" ((rf "newtypeFieldTy" None)) false))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "newtypeFieldTy"))) (DoExpr (ETuple (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeFieldTy" (EVar "t2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EBlock (DoLet false false (PTuple (PVar "bs2") (PVar "c")) (EApp (EApp (EVar "mapLetBindsB") (EVar "f")) (EVar "binds"))) (DoExpr (ETuple (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EVar "bs2")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "d2") (PVar "c")) (EApp (EApp (EVar "mapTyInDecl") (EVar "f")) (EVar "d"))) (DoExpr (ETuple (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EVar "d2")) (EVar "c")))))
(DTypeSig false "mapVariantsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyTuple (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Bool")))))
(DFunDef false "mapVariantsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapVariantsB" ((PVar "f") (PCons (PVar "v") (PVar "vs"))) (EBlock (DoLet false false (PTuple (PVar "v2") (PVar "c1")) (EApp (EApp (EVar "mapVariantB") (EVar "f")) (EVar "v"))) (DoLet false false (PTuple (PVar "vs2") (PVar "c2")) (EApp (EApp (EVar "mapVariantsB") (EVar "f")) (EVar "vs"))) (DoExpr (ETuple (EBinOp "::" (EVar "v2") (EVar "vs2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapVariantB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Variant") (TyTuple (TyCon "Variant") (TyCon "Bool")))))
(DFunDef false "mapVariantB" ((PVar "f") (PCon "Variant" (PVar "n") (PCon "ConPos" (PVar "tys")))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoExpr (ETuple (EApp (EApp (EVar "Variant") (EVar "n")) (EApp (EVar "ConPos") (EVar "tys2"))) (EVar "c")))))
(DFunDef false "mapVariantB" ((PVar "f") (PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fields") (PVar "omitted")))) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "c")) (EApp (EApp (EVar "mapFieldsB") (EVar "f")) (EVar "fields"))) (DoExpr (ETuple (EApp (EApp (EVar "Variant") (EVar "n")) (EApp (EApp (EVar "ConNamed") (EVar "fs2")) (EVar "omitted"))) (EVar "c")))))
(DTypeSig false "mapFieldsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyTuple (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Bool")))))
(DFunDef false "mapFieldsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapFieldsB" ((PVar "f") (PCons (PCon "Field" (PVar "n") (PVar "t")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapFieldsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "Field") (EVar "n")) (EVar "t2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapPropParamsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyTuple (TyApp (TyCon "List") (TyCon "PropParam")) (TyCon "Bool")))))
(DFunDef false "mapPropParamsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapPropParamsB" ((PVar "f") (PCons (PCon "PropParam" (PVar "n") (PVar "l") (PVar "b") (PVar "t")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapPropParamsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PropParam") (EVar "n")) (EVar "l")) (EVar "b")) (EVar "t2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapIfaceMethodsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyTuple (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Bool")))))
(DFunDef false "mapIfaceMethodsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapIfaceMethodsB" ((PVar "f") (PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PTuple (PVar "m2") (PVar "c1")) (EApp (EApp (EVar "mapIfaceMethodB") (EVar "f")) (EVar "m"))) (DoLet false false (PTuple (PVar "ms2") (PVar "c2")) (EApp (EApp (EVar "mapIfaceMethodsB") (EVar "f")) (EVar "ms"))) (DoExpr (ETuple (EBinOp "::" (EVar "m2") (EVar "ms2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapIfaceMethodB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "IfaceMethod") (TyCon "Bool")))))
(DFunDef false "mapIfaceMethodB" ((PVar "f") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "mloc"))) (EBlock (DoLet false false (PTuple (PVar "ty2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "ty"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty2")) (EVar "None")) (EVar "mloc")) (EVar "c")))))
(DFunDef false "mapIfaceMethodB" ((PVar "f") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "cs"))) (PVar "mloc"))) (EBlock (DoLet false false (PTuple (PVar "ty2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "ty"))) (DoLet false false (PTuple (PVar "cs2") (PVar "c2")) (EApp (EApp (EVar "mapFunClausesB") (EVar "f")) (EVar "cs"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty2")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EVar "cs2")))) (EVar "mloc")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapRequiresB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyTuple (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Bool")))))
(DFunDef false "mapRequiresB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapRequiresB" ((PVar "f") (PCons (PAs "r" (PRec "Require" ((rf "requireArgs" (PVar "tys"))) false)) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c1")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapRequiresB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVariantUpdate "Require" (EVar "r") ((fa "requireArgs" (EVar "tys2")))) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapImplMethodsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyTuple (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Bool")))))
(DFunDef false "mapImplMethodsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapImplMethodsB" ((PVar "f") (PCons (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapImplMethodsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "ps")) (EVar "e2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapLetBindsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyTuple (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Bool")))))
(DFunDef false "mapLetBindsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapLetBindsB" ((PVar "f") (PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "cs2") (PVar "c1")) (EApp (EApp (EVar "mapFunClausesB") (EVar "f")) (EVar "clauses"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapLetBindsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EVar "cs2")) (EVar "site")) (EVar "bid")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapFunClause" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "mapFunClause" ((PVar "g") (PCon "FunClause" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "FunClause") (EVar "ps")) (EApp (EVar "g") (EVar "b"))))
(DTypeSig false "mapFunClausesB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool")))))
(DFunDef false "mapFunClausesB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapFunClausesB" ((PVar "f") (PCons (PCon "FunClause" (PVar "ps") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapFunClausesB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "e2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapTyInExpr" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "mapTyInExpr" (PWild (PCon "ELit" (PVar "l"))) (ETuple (EApp (EVar "ELit") (EVar "l")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EVar" (PVar "n"))) (ETuple (EApp (EVar "EVar") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "EApp") (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELam" (PVar "ps") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "c1")) (EApp (EApp (EVar "mapTyInPats") (EVar "f")) (EVar "ps"))) (DoLet false false (PTuple (PVar "b2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "ELam") (EVar "ps2")) (EVar "b2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "e1b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e1"))) (DoLet false false (PTuple (PVar "e2b") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e1b")) (EVar "e2b")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "arms2") (PVar "c2")) (EApp (EApp (EVar "mapArmsB") (EVar "f")) (EVar "arms"))) (DoExpr (ETuple (EApp (EApp (EVar "EMatch") (EVar "e0b")) (EVar "arms2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBlock (DoLet false false (PTuple (PVar "cb") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "c"))) (DoLet false false (PTuple (PVar "tb") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "elb") (PVar "c3")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "el"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EIf") (EVar "cb")) (EVar "tb")) (EVar "elb")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "a2")) (EVar "b2")) (EVar "r")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EUnOp" (PVar "op") (PVar "a") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EVar "a2")) (EVar "r")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EFieldAccess" (PVar "e0") (PVar "n") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "e0b")) (EVar "n")) (EVar "r")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ETuple" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "ETuple") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EListLit" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "EListLit") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EArrayLit" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "EArrayLit") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PTuple (PVar "lo2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "hi"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERangeList") (EVar "lo2")) (EVar "hi2")) (EVar "incl")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PTuple (PVar "lo2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "hi"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERangeArray") (EVar "lo2")) (EVar "hi2")) (EVar "incl")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "lo2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi2") (PVar "c3")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "hi"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "ESlice") (EVar "e0b")) (EVar "lo2")) (EVar "hi2")) (EVar "incl")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELetGroup" (PVar "binds") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "bs2") (PVar "c1")) (EApp (EApp (EVar "mapLetBindsB") (EVar "f")) (EVar "binds"))) (DoLet false false (PTuple (PVar "e2b") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e2"))) (DoExpr (ETuple (EApp (EApp (EVar "ELetGroup") (EVar "bs2")) (EVar "e2b")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" (PWild (PCon "ESection" (PCon "SecBare" (PVar "op") (PVar "at")))) (ETuple (EApp (EVar "ESection") (EApp (EApp (EVar "SecBare") (EVar "op")) (EVar "at"))) (EVar "False")))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e0") (PVar "at")))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EVar "e0b")) (EVar "at"))) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESection" (PCon "SecLeft" (PVar "e0") (PVar "op") (PVar "at")))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecLeft") (EVar "e0b")) (EVar "op")) (EVar "at"))) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "i2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "i"))) (DoExpr (ETuple (EApp (EApp (EVar "EIndex") (EVar "e0b")) (EVar "i2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "EAnnot") (EVar "e0b")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "EHeadAnnot") (EVar "e0b")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EBlock" (PVar "stmts"))) (EBlock (DoLet false false (PTuple (PVar "ss2") (PVar "c")) (EApp (EApp (EVar "mapDoStmtsB") (EVar "f")) (EVar "stmts"))) (DoExpr (ETuple (EApp (EVar "EBlock") (EVar "ss2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EBlock (DoLet false false (PTuple (PVar "ss2") (PVar "c")) (EApp (EApp (EVar "mapDoStmtsB") (EVar "f")) (EVar "stmts"))) (DoExpr (ETuple (EApp (EApp (EVar "EDo") (EVar "d")) (EVar "ss2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EStringInterp" (PVar "parts"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "c")) (EApp (EApp (EVar "mapInterpsB") (EVar "f")) (EVar "parts"))) (DoExpr (ETuple (EApp (EVar "EStringInterp") (EVar "ps2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EGuards" (PVar "arms"))) (EBlock (DoLet false false (PTuple (PVar "as2") (PVar "c")) (EApp (EApp (EVar "mapGuardArmsB") (EVar "f")) (EVar "arms"))) (DoExpr (ETuple (EApp (EVar "EGuards") (EVar "as2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERecordCreate" (PVar "n") (PVar "org") (PVar "fs"))) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "c")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "fs"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "n")) (EVar "org")) (EVar "fs2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "fs2") (PVar "c2")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "fs"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "e0b")) (EVar "fs2")) (EVar "r")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EVariantUpdate" (PVar "cn") (PVar "org") (PVar "e0") (PVar "fs"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "fs2") (PVar "c2")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "fs"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "cn")) (EVar "org")) (EVar "e0b")) (EVar "fs2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EBlock (DoLet false false (PTuple (PVar "kvs2") (PVar "c")) (EApp (EApp (EVar "mapKvsB") (EVar "f")) (EVar "kvs"))) (DoExpr (ETuple (EApp (EApp (EVar "EMapLit") (EVar "n")) (EVar "kvs2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EApp (EVar "ESetLit") (EVar "n")) (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EAsPat" (PVar "n") (PVar "e0"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EApp (EVar "EAsPat") (EVar "n")) (EVar "e0b")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EOrPat" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "EOrPat") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" (PWild (PCon "EMethodRef" (PVar "n"))) (ETuple (EApp (EVar "EMethodRef") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EDictApp" (PVar "n"))) (ETuple (EApp (EVar "EDictApp") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EVarAt" (PVar "n") (PVar "a"))) (ETuple (EApp (EApp (EVar "EVarAt") (EVar "n")) (EVar "a")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "ERef" (PVar "n") (PVar "r"))) (ETuple (EApp (EApp (EVar "ERef") (EVar "n")) (EVar "r")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EMethodAt" (PVar "n") (PVar "r") (PVar "ev"))) (ETuple (EApp (EApp (EApp (EVar "EMethodAt") (EVar "n")) (EVar "r")) (EVar "ev")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EDictAt" (PVar "n") (PVar "r") (PVar "ev"))) (ETuple (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")) (EVar "False")))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELoc" (PVar "l") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" (PWild (PCon "ENumLit" (PVar "n") (PVar "ev") (PVar "lx"))) (ETuple (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "ev")) (EVar "lx")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (ETuple (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "ev")) (EVar "lx")) (EVar "False")))
(DTypeSig false "mapTyInPat" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Pat") (TyTuple (TyCon "Pat") (TyCon "Bool")))))
(DFunDef false "mapTyInPat" ((PVar "f") (PVar "p")) (EIf (EApp (EVar "patHasAnnot") (EVar "p")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p")) (ETuple (EVar "p") (EVar "False"))))
(DTypeSig false "mapTyInPats" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))
(DFunDef false "mapTyInPats" ((PVar "f") (PVar "ps")) (EIf (EApp (EApp (EVar "any") (EVar "patHasAnnot")) (EVar "ps")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps")) (ETuple (EVar "ps") (EVar "False"))))
(DTypeSig false "mapAnnotsInPat" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Pat") (TyTuple (TyCon "Pat") (TyCon "Bool")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PAnn" (PVar "p") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "PAnn") (EVar "p2")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "h2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "h"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "PCons") (EVar "h2")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PTuple" (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EVar "PTuple") (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PList" (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EVar "PList") (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EVar "p2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "POr" (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EVar "POr") (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PRec" (PVar "n") (PVar "org") (PVar "fields") (PVar "open"))) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInFields") (EVar "f")) (EVar "fields"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EVar "fs2")) (EVar "open")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PLoc" (PVar "l") (PVar "p"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoExpr (ETuple (EApp (EApp (EVar "PLoc") (EVar "l")) (EVar "p2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" (PWild (PVar "p")) (ETuple (EVar "p") (EVar "False")))
(DTypeSig false "mapAnnotsInPats" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))
(DFunDef false "mapAnnotsInPats" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapAnnotsInPats" ((PVar "f") (PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "ps2") (PVar "c2")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EBinOp "::" (EVar "p2") (EVar "ps2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapAnnotsInFields" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")))))
(DFunDef false "mapAnnotsInFields" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapAnnotsInFields" ((PVar "f") (PCons (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "Some" (PVar "p"))) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapAnnotsInFields") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "p2"))) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapAnnotsInFields" ((PVar "f") (PCons (PVar "field") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "c")) (EApp (EApp (EVar "mapAnnotsInFields") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "field") (EVar "rest2")) (EVar "c")))))
(DTypeSig false "mapExprsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "mapExprsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapExprsB" ((PVar "f") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "es2") (PVar "c2")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EBinOp "::" (EVar "e2") (EVar "es2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapArmsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyTuple (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Bool")))))
(DFunDef false "mapArmsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapArmsB" ((PVar "f") (PCons (PCon "Arm" (PVar "p") (PVar "gs") (PVar "b")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c0")) (EApp (EApp (EVar "mapTyInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "gs2") (PVar "c1")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "gs"))) (DoLet false false (PTuple (PVar "b2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c3")) (EApp (EApp (EVar "mapArmsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "Arm") (EVar "p2")) (EVar "gs2")) (EVar "b2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "c0") (EVar "c1")) (EVar "c2")) (EVar "c3"))))))
(DTypeSig false "mapGuardsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool")))))
(DFunDef false "mapGuardsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapGuardsB" ((PVar "f") (PCons (PCon "GBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "g2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "g"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "GBool") (EVar "g2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapGuardsB" ((PVar "f") (PCons (PCon "GBind" (PVar "p") (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c0")) (EApp (EApp (EVar "mapTyInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "g2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "g"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p2")) (EVar "g2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EVar "c0") (EVar "c1")) (EVar "c2"))))))
(DTypeSig false "mapGuardArmsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyTuple (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Bool")))))
(DFunDef false "mapGuardArmsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapGuardArmsB" ((PVar "f") (PCons (PCon "GuardArm" (PVar "gs") (PVar "b")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "gs2") (PVar "c1")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "gs"))) (DoLet false false (PTuple (PVar "b2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c3")) (EApp (EApp (EVar "mapGuardArmsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GuardArm") (EVar "gs2")) (EVar "b2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DTypeSig false "mapDoStmtsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyTuple (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Bool")))))
(DFunDef false "mapDoStmtsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapDoStmtsB" ((PVar "f") (PCons (PVar "s") (PVar "ss"))) (EBlock (DoLet false false (PTuple (PVar "s2") (PVar "c1")) (EApp (EApp (EVar "mapDoStmtB") (EVar "f")) (EVar "s"))) (DoLet false false (PTuple (PVar "ss2") (PVar "c2")) (EApp (EApp (EVar "mapDoStmtsB") (EVar "f")) (EVar "ss"))) (DoExpr (ETuple (EBinOp "::" (EVar "s2") (EVar "ss2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapDoStmtB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "DoStmt") (TyTuple (TyCon "DoStmt") (TyCon "Bool")))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoExpr" (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EVar "DoExpr") (EVar "e2")) (EVar "c")))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoBind" (PVar "p") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapTyInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "e2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "DoBind") (EVar "p2")) (EVar "e2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e2")) (EVar "site")) (EVar "c")))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "DoAssign") (EVar "x")) (EVar "e2")) (EVar "c")))))
(DTypeSig false "mapInterpsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyTuple (TyApp (TyCon "List") (TyCon "InterpPart")) (TyCon "Bool")))))
(DFunDef false "mapInterpsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapInterpsB" ((PVar "f") (PCons (PCon "InterpStr" (PVar "s")) (PVar "rest0"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "c")) (EApp (EApp (EVar "mapInterpsB") (EVar "f")) (EVar "rest0"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "InterpStr") (EVar "s")) (EVar "rest2")) (EVar "c")))))
(DFunDef false "mapInterpsB" ((PVar "f") (PCons (PCon "InterpExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapInterpsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "InterpExpr") (EVar "e2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapFieldAssignsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyTuple (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Bool")))))
(DFunDef false "mapFieldAssignsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapFieldAssignsB" ((PVar "f") (PCons (PCon "FieldAssign" (PVar "n") (PVar "v")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "v"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "v2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapFieldAssign" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign"))))
(DFunDef false "mapFieldAssign" ((PVar "g") (PCon "FieldAssign" (PVar "n") (PVar "v"))) (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EApp (EVar "g") (EVar "v"))))
(DTypeSig false "mapKvsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyCon "Bool")))))
(DFunDef false "mapKvsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapKvsB" ((PVar "f") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "k2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "k"))) (DoLet false false (PTuple (PVar "v2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "v"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c3")) (EApp (EApp (EVar "mapKvsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DData Public "SiblingPair" () ((variant "SiblingPair" (ConNamed (field "spSibling" (TyCon "String")) (field "spSubject" (TyCon "String"))))) ())
(DTypeSig true "arithDispatchMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "+"))) (EApp (EVar "Some") (ELit (LString "add"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "-"))) (EApp (EVar "Some") (ELit (LString "sub"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "*"))) (EApp (EVar "Some") (ELit (LString "mul"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "/"))) (EApp (EVar "Some") (ELit (LString "div"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "%"))) (EApp (EVar "Some") (ELit (LString "rem"))))
(DFunDef false "arithDispatchMethod" (PWild) (EVar "None"))
(DTypeSig true "binopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "binopMethod" ((PLit (LString "=="))) (EApp (EVar "Some") (ELit (LString "eq"))))
(DFunDef false "binopMethod" ((PLit (LString "/="))) (EApp (EVar "Some") (ELit (LString "eq"))))
(DFunDef false "binopMethod" ((PLit (LString "<"))) (EApp (EVar "Some") (ELit (LString "lt"))))
(DFunDef false "binopMethod" ((PLit (LString ">"))) (EApp (EVar "Some") (ELit (LString "gt"))))
(DFunDef false "binopMethod" ((PLit (LString "<="))) (EApp (EVar "Some") (ELit (LString "lte"))))
(DFunDef false "binopMethod" ((PLit (LString ">="))) (EApp (EVar "Some") (ELit (LString "gte"))))
(DFunDef false "binopMethod" ((PLit (LString "++"))) (EApp (EVar "Some") (ELit (LString "append"))))
(DFunDef false "binopMethod" (PWild) (EVar "None"))
(DTypeSig true "binopDispatchMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "binopDispatchMethod" ((PVar "op")) (EMatch (EApp (EVar "arithDispatchMethod") (EVar "op")) (arm (PCon "Some" (PVar "method")) () (EApp (EVar "Some") (EVar "method"))) (arm (PCon "None") () (EApp (EVar "binopMethod") (EVar "op")))))
(DTypeSig true "unopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unopMethod" ((PLit (LString "-"))) (EApp (EVar "Some") (ELit (LString "negate"))))
(DFunDef false "unopMethod" (PWild) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "Lit" () ((variant "LInt" (ConPos (TyCon "Int"))) (variant "LFloat" (ConPos (TyCon "Float"))) (variant "LU64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "LI64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "LString" (ConPos (TyCon "String"))) (variant "LChar" (ConPos (TyCon "String"))) (variant "LByte" (ConPos (TyCon "Int"))) (variant "LBool" (ConPos (TyCon "Bool"))) (variant "LUnit" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Lit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LInt" (PVar "$der$a0")) (PCon "LInt" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LFloat" (PVar "$der$a0")) (PCon "LFloat" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LU64" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LU64" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "LI64" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LI64" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "LString" (PVar "$der$a0")) (PCon "LString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LChar" (PVar "$der$a0")) (PCon "LChar" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LByte" (PVar "$der$a0")) (PCon "LByte" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LBool" (PVar "$der$a0")) (PCon "LBool" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LUnit") (PCon "LUnit")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Loc" () ((variant "Loc" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Loc")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Loc" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "Loc" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DTypeSig true "locLine" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locLine" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig true "noDeclLoc" (TyCon "Loc"))
(DFunDef false "noDeclLoc" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))
(DTypeSig true "declHeadSite" (TyCon "Loc"))
(DFunDef false "declHeadSite" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<declaration head>"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "variantArity" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "variantArity" ((PCon "Variant" (PVar "n") (PCon "ConPos" (PVar "tys")))) (ETuple (EVar "n") (EApp (EMethodRef "length") (EVar "tys"))))
(DFunDef false "variantArity" ((PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fs") PWild))) (ETuple (EVar "n") (EApp (EMethodRef "length") (EVar "fs"))))
(DData Public "TyConOrigin" () ((variant "OriginUnresolved" (ConPos)) (variant "OriginBuiltin" (ConPos)) (variant "OriginModule" (ConPos (TyCon "String")))) ())
(DTypeSig true "ifaceIdentity" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceIdentity" ((PCon "OriginModule" (PVar "m")) (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "ifaceIdentity" ((PCon "OriginUnresolved") PWild) (ELit (LString "")))
(DFunDef false "ifaceIdentity" ((PCon "OriginBuiltin") PWild) (ELit (LString "")))
(DTypeSig true "identityName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "identityName" ((PVar "key")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "::"))) (EVar "key")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp ">" (EVar "at") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "key"))) (EVar "key"))) (arm PWild () (EVar "key"))))
(DTypeSig true "ifaceIdMatches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ifaceIdMatches" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "/=" (EVar "a") (ELit (LString ""))) (EBinOp "==" (EVar "a") (EVar "b"))))
(DTypeSig true "defaultReceiverDict" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "defaultReceiverDict" ((PVar "method")) (EBinOp "++" (EBinOp "++" (ELit (LString "$self_")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DData Public "Ns" () ((variant "NsType" (ConPos)) (variant "NsIface" (ConPos)) (variant "NsMethod" (ConPos)) (variant "NsCtor" (ConPos)) (variant "NsField" (ConPos)) (variant "NsValue" (ConPos)) (variant "NsEffect" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Ns")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NsType") (PCon "NsType")) () (EVar "True")) (arm (PTuple (PCon "NsIface") (PCon "NsIface")) () (EVar "True")) (arm (PTuple (PCon "NsMethod") (PCon "NsMethod")) () (EVar "True")) (arm (PTuple (PCon "NsCtor") (PCon "NsCtor")) () (EVar "True")) (arm (PTuple (PCon "NsField") (PCon "NsField")) () (EVar "True")) (arm (PTuple (PCon "NsValue") (PCon "NsValue")) () (EVar "True")) (arm (PTuple (PCon "NsEffect") (PCon "NsEffect")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Ns")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NsType") (PCon "NsType")) () (EVar "Eq")) (arm (PTuple (PCon "NsType") (PCon "NsIface")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsMethod")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsCtor")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsType") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsIface") (PCon "NsIface")) () (EVar "Eq")) (arm (PTuple (PCon "NsIface") (PCon "NsMethod")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsCtor")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsIface") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsMethod") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsMethod") (PCon "NsMethod")) () (EVar "Eq")) (arm (PTuple (PCon "NsMethod") (PCon "NsCtor")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsMethod") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsCtor") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsCtor") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsCtor") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsCtor") (PCon "NsCtor")) () (EVar "Eq")) (arm (PTuple (PCon "NsCtor") (PCon "NsField")) () (EVar "Lt")) (arm (PTuple (PCon "NsCtor") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsCtor") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsField") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsCtor")) () (EVar "Gt")) (arm (PTuple (PCon "NsField") (PCon "NsField")) () (EVar "Eq")) (arm (PTuple (PCon "NsField") (PCon "NsValue")) () (EVar "Lt")) (arm (PTuple (PCon "NsField") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsValue") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsCtor")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsField")) () (EVar "Gt")) (arm (PTuple (PCon "NsValue") (PCon "NsValue")) () (EVar "Eq")) (arm (PTuple (PCon "NsValue") (PCon "NsEffect")) () (EVar "Lt")) (arm (PTuple (PCon "NsEffect") (PCon "NsType")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsIface")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsMethod")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsCtor")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsField")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsValue")) () (EVar "Gt")) (arm (PTuple (PCon "NsEffect") (PCon "NsEffect")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Ns")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NsType") () (ELit (LString "NsType"))) (arm (PCon "NsIface") () (ELit (LString "NsIface"))) (arm (PCon "NsMethod") () (ELit (LString "NsMethod"))) (arm (PCon "NsCtor") () (ELit (LString "NsCtor"))) (arm (PCon "NsField") () (ELit (LString "NsField"))) (arm (PCon "NsValue") () (ELit (LString "NsValue"))) (arm (PCon "NsEffect") () (ELit (LString "NsEffect")))))))
(DData Abstract "IdentOrigin" () ((variant "IdentBuiltin" (ConPos)) (variant "IdentModule" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "IdentOrigin")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IdentBuiltin") (PCon "IdentBuiltin")) () (EVar "True")) (arm (PTuple (PCon "IdentModule" (PVar "$der$a0")) (PCon "IdentModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "IdentOrigin")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IdentBuiltin") (PCon "IdentBuiltin")) () (EVar "Eq")) (arm (PTuple (PCon "IdentBuiltin") (PCon "IdentModule" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "IdentModule" (PVar "$der$a0")) (PCon "IdentBuiltin")) () (EVar "Gt")) (arm (PTuple (PCon "IdentModule" (PVar "$der$a0")) (PCon "IdentModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "IdentOrigin")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IdentBuiltin") () (ELit (LString "IdentBuiltin"))) (arm (PCon "IdentModule" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "IdentModule ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "identOriginFold" (TyFun (TyVar "a") (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "IdentOrigin") (TyVar "a")))))
(DFunDef false "identOriginFold" ((PVar "onBuiltin") PWild (PCon "IdentBuiltin")) (EVar "onBuiltin"))
(DFunDef false "identOriginFold" (PWild (PVar "onModule") (PCon "IdentModule" (PVar "mid"))) (EApp (EVar "onModule") (EVar "mid")))
(DTypeSig true "identOriginBuiltin" (TyCon "IdentOrigin"))
(DFunDef false "identOriginBuiltin" () (EVar "IdentBuiltin"))
(DData Public "Ident" () ((variant "Ident" (ConPos (TyCon "Ns") (TyCon "IdentOrigin") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Ident")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Ident" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Ident" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Ord" ((TyCon "Ident")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Ident" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Ident" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "Ident")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Ident" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ident ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "ModuleHome" () ((variant "StdlibHome" (ConPos)) (variant "RootHome" (ConPos (TyCon "String"))) (variant "DependencyHome" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ModuleHome")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibHome") (PCon "StdlibHome")) () (EVar "True")) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "RootHome" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "ModuleHome")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibHome") (PCon "StdlibHome")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibHome") (PCon "RootHome" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "StdlibHome") (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Lt")) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "StdlibHome")) () (EVar "Gt")) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "RootHome" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RootHome" (PVar "$der$a0")) (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Lt")) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "StdlibHome")) () (EVar "Gt")) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "RootHome" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DependencyHome" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "ModuleHome")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "StdlibHome") () (ELit (LString "StdlibHome"))) (arm (PCon "RootHome" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RootHome ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DependencyHome" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DependencyHome ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ModuleId" () ((variant "ModuleAt" (ConPos (TyCon "ModuleHome") (TyApp (TyCon "List") (TyCon "String")))) (variant "ModuleFile" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ModuleId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ModuleFile" (PVar "$der$a0")) (PCon "ModuleFile" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "ModuleId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PTuple (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleFile" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "ModuleFile" (PVar "$der$a0")) (PCon "ModuleAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Gt")) (arm (PTuple (PCon "ModuleFile" (PVar "$der$a0")) (PCon "ModuleFile" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "ModuleId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ModuleAt" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleAt ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ModuleFile" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ModuleFile ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "moduleKey" (TyFun (TyCon "ModuleId") (TyCon "String")))
(DFunDef false "moduleKey" ((PCon "ModuleAt" (PCon "DependencyHome" (PVar "name") PWild) (PVar "segments"))) (EApp (EApp (EVar "join") (ELit (LString "."))) (EBinOp "::" (EVar "name") (EVar "segments"))))
(DFunDef false "moduleKey" ((PCon "ModuleAt" PWild (PVar "segments"))) (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "segments")))
(DFunDef false "moduleKey" ((PCon "ModuleFile" (PVar "path"))) (EVar "path"))
(DTypeSig true "identOriginOf" (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "IdentOrigin"))))
(DFunDef false "identOriginOf" ((PCon "OriginUnresolved")) (EVar "None"))
(DFunDef false "identOriginOf" ((PCon "OriginBuiltin")) (EApp (EVar "Some") (EVar "IdentBuiltin")))
(DFunDef false "identOriginOf" ((PCon "OriginModule" (PVar "mid"))) (EIf (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "IdentModule") (EVar "mid")))))
(DTypeSig true "mkIdent" (TyFun (TyCon "Ns") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ident"))))))
(DFunDef false "mkIdent" ((PVar "ns") (PVar "origin") (PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "io")) (EApp (EApp (EApp (EVar "Ident") (EVar "ns")) (EVar "io")) (EVar "name")))) (EApp (EVar "identOriginOf") (EVar "origin"))))
(DTypeSig true "identModule" (TyFun (TyCon "Ident") (TyCon "String")))
(DFunDef false "identModule" ((PCon "Ident" PWild (PVar "origin") PWild)) (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString "core"))) (ELam ((PVar "m")) (EVar "m"))) (EVar "origin")))
(DData Public "TabKey" () ((variant "TkIdent" (ConPos (TyCon "Ident"))) (variant "TkBare" (ConPos (TyCon "Ns") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "TabKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TkIdent" (PVar "$der$a0")) (PCon "TkIdent" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TkBare" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "TabKey")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TkIdent" (PVar "$der$a0")) (PCon "TkIdent" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TkIdent" (PVar "$der$a0")) (PCon "TkBare" (PVar "$der$b0") (PVar "$der$b1"))) () (EVar "Lt")) (arm (PTuple (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TkIdent" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TkBare" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "TabKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TkIdent" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TkIdent ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TkBare" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TkBare ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "tabKeyOf" (TyFun (TyCon "Ns") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "TabKey")))))
(DFunDef false "tabKeyOf" ((PVar "ns") (PVar "origin") (PVar "name")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EVar "origin")) (EVar "name")) (arm (PCon "Some" (PVar "ident")) () (EApp (EVar "TkIdent") (EVar "ident"))) (arm (PCon "None") () (EApp (EApp (EVar "TkBare") (EVar "ns")) (EVar "name")))))
(DTypeSig true "tabKeyName" (TyFun (TyCon "TabKey") (TyCon "String")))
(DFunDef false "tabKeyName" ((PCon "TkIdent" (PCon "Ident" PWild PWild (PVar "name")))) (EVar "name"))
(DFunDef false "tabKeyName" ((PCon "TkBare" PWild (PVar "name"))) (EVar "name"))
(DTypeSig true "tabKeyEq" (TyFun (TyCon "TabKey") (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "tabKeyEq" ((PCon "TkIdent" (PCon "Ident" (PVar "ns1") (PVar "o1") (PVar "n1"))) (PCon "TkIdent" (PCon "Ident" (PVar "ns2") (PVar "o2") (PVar "n2")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EBinOp "==" (EVar "ns1") (EVar "ns2"))) (EBinOp "==" (EVar "o1") (EVar "o2"))))
(DFunDef false "tabKeyEq" ((PCon "TkBare" (PVar "ns1") (PVar "n1")) (PCon "TkBare" (PVar "ns2") (PVar "n2"))) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EBinOp "==" (EVar "ns1") (EVar "ns2"))))
(DFunDef false "tabKeyEq" (PWild PWild) (EVar "False"))
(DTypeSig true "lookupTab" (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "lookupTab" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupTab" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "lookupTab") (EVar "k")) (EVar "rest"))))
(DTypeSig true "tabHasName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyCon "Bool"))))
(DFunDef false "tabHasName" (PWild (PList)) (EVar "False"))
(DFunDef false "tabHasName" ((PVar "n") (PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "tabKeyName") (EVar "k")) (EVar "n")) (EApp (EApp (EVar "tabHasName") (EVar "n")) (EVar "rest"))))
(DTypeSig true "sameTyConHead" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool"))))))
(DFunDef false "sameTyConHead" ((PVar "n1") (PVar "o1") (PVar "n2") (PVar "o2")) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EApp (EVar "not") (EApp (EApp (EVar "tyConIdsConflict") (EVar "o1")) (EVar "o2")))))
(DTypeSig false "tyConIdsConflict" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "TyConOrigin") (TyCon "Bool"))))
(DFunDef false "tyConIdsConflict" ((PCon "OriginBuiltin") (PCon "OriginModule" (PVar "mid"))) (EBinOp "/=" (EVar "mid") (ELit (LString ""))))
(DFunDef false "tyConIdsConflict" ((PCon "OriginModule" (PVar "mid")) (PCon "OriginBuiltin")) (EBinOp "/=" (EVar "mid") (ELit (LString ""))))
(DFunDef false "tyConIdsConflict" ((PCon "OriginModule" (PVar "m1")) (PCon "OriginModule" (PVar "m2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "m1") (ELit (LString ""))) (EBinOp "/=" (EVar "m2") (ELit (LString "")))) (EBinOp "/=" (EVar "m1") (EVar "m2"))))
(DFunDef false "tyConIdsConflict" (PWild PWild) (EVar "False"))
(DData Public "Ty" () ((variant "TyCon" (ConNamed (field "tyConName" (TyCon "String")) (field "tyConLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "tyConOrigin" (TyCon "TyConOrigin")))) (variant "TyVar" (ConPos (TyCon "String"))) (variant "TyApp" (ConPos (TyCon "Ty") (TyCon "Ty"))) (variant "TyFun" (ConPos (TyCon "Ty") (TyCon "Ty"))) (variant "TyTuple" (ConPos (TyApp (TyCon "List") (TyCon "Ty")))) (variant "TyEffect" (ConPos (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (variant "TyConstrained" (ConPos (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Ty"))) (variant "TyNamed" (ConPos (TyCon "String") (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (variant "TyQual" (ConPos (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TyRow" (ConPos (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "TyAuth" (ConPos (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "EffAtomTy" () ((variant "EffAtomTy" (ConNamed (field "eatLabel" (TyCon "String")) (field "eatOrigin" (TyCon "TyConOrigin")) (field "eatParam" (TyCon "EffParamTy")) (field "eatLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "eatPattern" (TyCon "Bool"))))) ())
(DData Public "EffParamTy" () ((variant "EPTop" (ConPos)) (variant "EPLit" (ConPos (TyCon "String"))) (variant "EPName" (ConPos (TyCon "String"))) (variant "EPSet" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "EPProduct" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))) (variant "EPIn" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyCon "String")))) ())
(DTypeSig true "effAtomBare" (TyFun (TyCon "String") (TyCon "EffAtomTy")))
(DFunDef false "effAtomBare" ((PVar "l")) (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "l")) (fa "eatOrigin" (EVar "OriginUnresolved")) (fa "eatParam" (EVar "EPTop")) (fa "eatLoc" (EVar "None")) (fa "eatPattern" (EVar "False")))))
(DTypeSig true "patBoundNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patBoundNames" ((PVar "p")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EListLit)))
(DTypeSig false "patNamesOnto" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "patNamesOnto" ((PCon "PVar" (PVar "x") PWild PWild) (PVar "names")) (EBinOp "::" (EVar "x") (EVar "names")))
(DFunDef false "patNamesOnto" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps"))) (PVar "names")) (EApp (EApp (EVar "patListNamesOnto") (EVar "ps")) (EVar "names")))
(DFunDef false "patNamesOnto" ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "h")) (EApp (EApp (EVar "patNamesOnto") (EVar "t")) (EVar "names"))))
(DFunDef false "patNamesOnto" ((PCon "PAs" (PVar "x") PWild PWild (PVar "p")) (PVar "names")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EVar "names"))))
(DFunDef false "patNamesOnto" ((POr (PCon "POr" (PCons (PVar "p") PWild)) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EVar "names")))
(DFunDef false "patNamesOnto" ((PCon "PRec" PWild PWild (PVar "fields") PWild) (PVar "names")) (EApp (EApp (EVar "recPatNamesOnto") (EVar "fields")) (EVar "names")))
(DFunDef false "patNamesOnto" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList))) (PVar "names")) (EVar "names"))
(DTypeSig false "patListNamesOnto" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "patListNamesOnto" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "patListNamesOnto" ((PCons (PVar "p") (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EApp (EApp (EVar "patListNamesOnto") (EVar "rest")) (EVar "names"))))
(DTypeSig false "recPatNamesOnto" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "recPatNamesOnto" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "recPatNamesOnto" ((PCons (PCon "RecPatField" (PVar "label") PWild PWild (PCon "None")) (PVar "rest")) (PVar "names")) (EBinOp "::" (EVar "label") (EApp (EApp (EVar "recPatNamesOnto") (EVar "rest")) (EVar "names"))))
(DFunDef false "recPatNamesOnto" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p"))) (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "patNamesOnto") (EVar "p")) (EApp (EApp (EVar "recPatNamesOnto") (EVar "rest")) (EVar "names"))))
(DTypeSig false "recPatFieldNames" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recPatFieldNames" ((PCon "RecPatField" (PVar "label") PWild PWild (PCon "None"))) (EListLit (EVar "label")))
(DFunDef false "recPatFieldNames" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patBoundNames") (EVar "p")))
(DTypeSig true "patBinders" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "patBinders" ((PVar "p")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EListLit)))
(DTypeSig false "bindersOnto" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "bindersOnto" ((PCon "PVar" (PVar "x") PWild (PVar "b")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "x") (EVar "b")) (EVar "acc")))
(DFunDef false "bindersOnto" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps"))) (PVar "acc")) (EApp (EApp (EVar "bindersListOnto") (EVar "ps")) (EVar "acc")))
(DFunDef false "bindersOnto" ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "h")) (EApp (EApp (EVar "bindersOnto") (EVar "t")) (EVar "acc"))))
(DFunDef false "bindersOnto" ((PCon "PAs" (PVar "x") PWild (PVar "b") (PVar "p")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "x") (EVar "b")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EVar "acc"))))
(DFunDef false "bindersOnto" ((POr (PCon "POr" (PCons (PVar "p") PWild)) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EVar "acc")))
(DFunDef false "bindersOnto" ((PCon "PRec" PWild PWild (PVar "fields") PWild) (PVar "acc")) (EApp (EApp (EVar "recBindersOnto") (EVar "fields")) (EVar "acc")))
(DFunDef false "bindersOnto" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList))) (PVar "acc")) (EVar "acc"))
(DTypeSig false "bindersListOnto" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "bindersListOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bindersListOnto" ((PCons (PVar "p") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EApp (EApp (EVar "bindersListOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig false "recBindersOnto" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "recBindersOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "recBindersOnto" ((PCons (PCon "RecPatField" (PVar "label") PWild (PVar "b") (PCon "None")) (PVar "rest")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "label") (EVar "b")) (EApp (EApp (EVar "recBindersOnto") (EVar "rest")) (EVar "acc"))))
(DFunDef false "recBindersOnto" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p"))) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "bindersOnto") (EVar "p")) (EApp (EApp (EVar "recBindersOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig true "patBindings" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patBindings" () (EVar "patBoundNames"))
(DTypeSig true "patHasOr" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patHasOr" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "patHasOr" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "ps")))
(DFunDef false "patHasOr" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "patHasOr") (EVar "a")) (EApp (EVar "patHasOr") (EVar "b"))))
(DFunDef false "patHasOr" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "ps")))
(DFunDef false "patHasOr" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "ps")))
(DFunDef false "patHasOr" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "patHasOr" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "any") (EVar "recFieldHasOr")) (EVar "fields")))
(DFunDef false "patHasOr" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "patHasOr" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig true "patHasAnnot" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patHasAnnot" ((PCon "PAnn" PWild PWild)) (EVar "True"))
(DFunDef false "patHasAnnot" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "patHasAnnot") (EVar "a")) (EApp (EVar "patHasAnnot") (EVar "b"))))
(DFunDef false "patHasAnnot" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patHasAnnot") (EVar "p")))
(DFunDef false "patHasAnnot" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "patHasAnnot")) (EVar "ps")))
(DFunDef false "patHasAnnot" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "any") (EVar "recFieldHasAnnot")) (EVar "fields")))
(DFunDef false "patHasAnnot" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig false "recFieldHasAnnot" (TyFun (TyCon "RecPatField") (TyCon "Bool")))
(DFunDef false "recFieldHasAnnot" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patHasAnnot") (EVar "p")))
(DFunDef false "recFieldHasAnnot" (PWild) (EVar "False"))
(DTypeSig true "patAnnotTys" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "patAnnotTys" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EBinOp "::" (EVar "t") (EApp (EVar "patAnnotTys") (EVar "p"))))
(DFunDef false "patAnnotTys" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patAnnotTys") (EVar "a")) (EApp (EVar "patAnnotTys") (EVar "b"))))
(DFunDef false "patAnnotTys" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patAnnotTys") (EVar "p")))
(DFunDef false "patAnnotTys" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patAnnotTys")) (EVar "ps")))
(DFunDef false "patAnnotTys" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "recFieldAnnotTys")) (EVar "fields")))
(DFunDef false "patAnnotTys" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EListLit))
(DTypeSig false "recFieldAnnotTys" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "recFieldAnnotTys" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patAnnotTys") (EVar "p")))
(DFunDef false "recFieldAnnotTys" (PWild) (EListLit))
(DTypeSig false "recFieldHasOr" (TyFun (TyCon "RecPatField") (TyCon "Bool")))
(DFunDef false "recFieldHasOr" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "recFieldHasOr" (PWild) (EVar "False"))
(DTypeSig true "orCandidates" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orCandidates" ((PVar "p")) (EIf (EApp (EVar "patHasOr") (EVar "p")) (EApp (EVar "orExpand") (EVar "p")) (EListLit (EVar "p"))))
(DTypeSig true "orCount" (TyFun (TyCon "Pat") (TyCon "Int")))
(DFunDef false "orCount" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "p")) (EApp (EApp (EVar "satAdd") (EVar "n")) (EApp (EVar "orCount") (EVar "p"))))) (ELit (LInt 0))) (EVar "ps")))
(DFunDef false "orCount" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EVar "orCountProduct") (EVar "ps")))
(DFunDef false "orCount" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "satMul") (EApp (EVar "orCount") (EVar "h"))) (EApp (EVar "orCount") (EVar "t"))))
(DFunDef false "orCount" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "orCountProduct") (EVar "ps")))
(DFunDef false "orCount" ((PCon "PList" (PVar "ps"))) (EApp (EVar "orCountProduct") (EVar "ps")))
(DFunDef false "orCount" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "orCount") (EVar "p")))
(DFunDef false "orCount" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "f")) (EApp (EApp (EVar "satMul") (EVar "n")) (EApp (EVar "recFieldCount") (EVar "f"))))) (ELit (LInt 1))) (EVar "fields")))
(DFunDef false "orCount" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "orCount") (EVar "p")))
(DFunDef false "orCount" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit (LInt 1)))
(DTypeSig true "orCountProduct" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "orCountProduct" ((PVar "ps")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "p")) (EApp (EApp (EVar "satMul") (EVar "n")) (EApp (EVar "orCount") (EVar "p"))))) (ELit (LInt 1))) (EVar "ps")))
(DTypeSig false "recFieldCount" (TyFun (TyCon "RecPatField") (TyCon "Int")))
(DFunDef false "recFieldCount" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "orCount") (EVar "p")))
(DFunDef false "recFieldCount" (PWild) (ELit (LInt 1)))
(DTypeSig false "orCountCeiling" (TyCon "Int"))
(DFunDef false "orCountCeiling" () (ELit (LInt 1000000)))
(DTypeSig false "satAdd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "satAdd" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "min") (EVar "orCountCeiling")) (EBinOp "+" (EVar "a") (EVar "b"))))
(DTypeSig false "satMul" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "satMul" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "min") (EVar "orCountCeiling")) (EBinOp "*" (EVar "a") (EVar "b"))))
(DTypeSig false "orExpand" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "orExpand" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "orExpand")) (EVar "ps")))
(DFunDef false "orExpand" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org"))) (EApp (EVar "orProduct") (EVar "ps"))))
(DFunDef false "orExpand" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoLet false false (PVar "ts") (EApp (EVar "orExpand") (EVar "t"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "h2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "PCons") (EVar "h2"))) (EVar "ts")))) (EApp (EVar "orExpand") (EVar "h"))))))
(DFunDef false "orExpand" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EMethodRef "map") (EVar "PTuple")) (EApp (EVar "orProduct") (EVar "ps"))))
(DFunDef false "orExpand" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EMethodRef "map") (EVar "PList")) (EApp (EVar "orProduct") (EVar "ps"))))
(DFunDef false "orExpand" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid"))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "orExpand" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "open"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fs")) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EVar "fs")) (EVar "open")))) (EApp (EVar "recFieldProduct") (EVar "fields"))))
(DFunDef false "orExpand" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EApp (EApp (EVar "PAnn") (EVar "q")) (EVar "t")))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "orExpand" ((PCon "PLoc" (PVar "l") (PVar "p"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "PLoc") (EVar "l"))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "orExpand" ((PVar "p")) (EListLit (EVar "p")))
(DTypeSig false "orProduct" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "orProduct" ((PList)) (EListLit (EListLit)))
(DFunDef false "orProduct" ((PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "orProduct") (EVar "ps"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "q")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "q") (EVar "$sec$s")))) (EVar "rest")))) (EApp (EVar "orExpand") (EVar "p"))))))
(DTypeSig false "recFieldProduct" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "RecPatField")))))
(DFunDef false "recFieldProduct" ((PList)) (EListLit (EListLit)))
(DFunDef false "recFieldProduct" ((PCons (PVar "f") (PVar "fs"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "recFieldProduct") (EVar "fs"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "g") (EVar "$sec$s")))) (EVar "rest")))) (EApp (EVar "recFieldCandidates") (EVar "f"))))))
(DTypeSig false "recFieldCandidates" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "RecPatField"))))
(DFunDef false "recFieldCandidates" ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "Some" (PVar "p")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "q"))))) (EApp (EVar "orExpand") (EVar "p"))))
(DFunDef false "recFieldCandidates" ((PVar "f")) (EListLit (EVar "f")))
(DTypeSig true "paramCandidates" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat")))))
(DFunDef false "paramCandidates" ((PVar "ps")) (EIf (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "ps")) (EApp (EVar "orProduct") (EVar "ps")) (EListLit (EVar "ps"))))
(DTypeSig true "armHasOr" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool"))))
(DFunDef false "armHasOr" ((PVar "pat") (PVar "guards")) (EBinOp "||" (EApp (EVar "patHasOr") (EVar "pat")) (EApp (EApp (EDictApp "any") (EVar "guardHasOr")) (EVar "guards"))))
(DTypeSig true "guardHasOr" (TyFun (TyCon "Guard") (TyCon "Bool")))
(DFunDef false "guardHasOr" ((PCon "GBind" (PVar "p") PWild)) (EApp (EVar "patHasOr") (EVar "p")))
(DFunDef false "guardHasOr" ((PCon "GBool" PWild)) (EVar "False"))
(DTypeSig true "recFieldBindings" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recFieldBindings" () (EVar "recPatFieldNames"))
(DTypeSig true "letBindName" (TyFun (TyCon "LetBind") (TyCon "String")))
(DFunDef false "letBindName" ((PCon "LetBind" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "declBinderNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declBinderNames" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "declBinderNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds")))
(DFunDef false "declBinderNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinderNames") (EVar "d")))
(DFunDef false "declBinderNames" (PWild) (EListLit))
(DTypeSig true "variantName" (TyFun (TyCon "Variant") (TyCon "String")))
(DFunDef false "variantName" ((PCon "Variant" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "fieldName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldName" ((PCon "Field" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "variantFieldTys" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "variantFieldTys" ((PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EVar "tys"))
(DFunDef false "variantFieldTys" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EMethodRef "map") (EVar "fieldTyOf")) (EVar "fs")))
(DTypeSig false "fieldTyOf" (TyFun (TyCon "Field") (TyCon "Ty")))
(DFunDef false "fieldTyOf" ((PCon "Field" PWild (PVar "t"))) (EVar "t"))
(DTypeSig true "implMethodName" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodName" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig true "ifaceMethodName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "propParamName" (TyFun (TyCon "PropParam") (TyCon "String")))
(DFunDef false "propParamName" ((PCon "PropParam" (PVar "x") PWild PWild PWild)) (EVar "x"))
(DTypeSig true "isPathThrough" (TyFun (TyCon "Expr") (TyFun (TyCon "FieldAssign") (TyCon "Bool"))))
(DFunDef false "isPathThrough" ((PVar "base") (PCon "FieldAssign" PWild (PCon "ERecordUpdate" (PCon "EFieldAccess" (PVar "copy") PWild PWild) PWild PWild))) (EApp (EApp (EVar "sameSource") (EVar "base")) (EVar "copy")))
(DFunDef false "isPathThrough" (PWild PWild) (EVar "False"))
(DTypeSig false "sameSource" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "sameSource" ((PCon "ELoc" (PAs "a" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) PWild) (PCon "ELoc" (PVar "b") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "/=" (ETuple (EVar "line") (EVar "col")) (ETuple (EVar "endLine") (EVar "endCol")))))
(DFunDef false "sameSource" ((PCon "EFieldAccess" (PVar "a") (PVar "f") PWild) (PCon "EFieldAccess" (PVar "b") (PVar "g") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "g")) (EApp (EApp (EVar "sameSource") (EVar "a")) (EVar "b"))))
(DFunDef false "sameSource" (PWild PWild) (EVar "False"))
(DTypeSig true "stripLocE" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripLocE" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripLocE") (EVar "e")))
(DFunDef false "stripLocE" ((PVar "e")) (EVar "e"))
(DTypeSig false "isWrittenLoc" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "isWrittenLoc" ((PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBinOp "||" (EBinOp "/=" (EVar "line") (EVar "endLine")) (EBinOp "/=" (EVar "col") (EVar "endCol"))))
(DTypeSig true "writtenLoc" (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "writtenLoc" ((PVar "loc")) (EIf (EApp (EVar "isWrittenLoc") (EVar "loc")) (EApp (EVar "Some") (EVar "loc")) (EVar "None")))
(DTypeSig true "placedPat" (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "placedPat" ((PVar "loc") (PVar "p")) (EIf (EBinOp "||" (EApp (EVar "holdsPlace") (EVar "p")) (EApp (EVar "not") (EApp (EVar "isWrittenLoc") (EVar "loc")))) (EVar "p") (EApp (EApp (EVar "PLoc") (EVar "loc")) (EVar "p"))))
(DTypeSig true "holdsPlace" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "holdsPlace" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PAs" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "True"))
(DFunDef false "holdsPlace" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig true "patLoc" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "patLoc" ((PCon "PLoc" (PVar "loc") PWild)) (EApp (EVar "Some") (EVar "loc")))
(DFunDef false "patLoc" ((POr (PCon "PVar" PWild (PVar "loc") PWild) (PCon "PAs" PWild (PVar "loc") PWild PWild))) (EApp (EVar "writtenLoc") (EVar "loc")))
(DFunDef false "patLoc" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "patLoc") (EVar "p")))
(DFunDef false "patLoc" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig true "stripLocP" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "stripLocP" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "stripLocP") (EVar "p")))
(DFunDef false "stripLocP" ((PVar "p")) (EVar "p"))
(DTypeSig true "dropPatPlaces" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "dropPatPlaces" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "dropPatPlaces") (EVar "p")))
(DFunDef false "dropPatPlaces" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EVar "dropPatPlaces") (EVar "h"))) (EApp (EVar "dropPatPlaces") (EVar "t"))))
(DFunDef false "dropPatPlaces" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "dropPatPlaces") (EVar "p"))))
(DFunDef false "dropPatPlaces" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EVar "dropPatPlaces")) (EVar "ps"))))
(DFunDef false "dropPatPlaces" ((PCon "PRec" (PVar "c") (PVar "org") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EApp (EMethodRef "map") (EVar "dropPatPlaces")) (EMethodRef "sub"))))) (EVar "fields"))) (EVar "rest")))
(DFunDef false "dropPatPlaces" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "dropPatPlaces") (EVar "p"))) (EVar "t")))
(DFunDef false "dropPatPlaces" ((PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig true "isWildPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isWildPat" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isWildPat" (PWild) (EVar "False"))
(DTypeSig true "effectDeclUnstamped" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Decl")))))))
(DFunDef false "effectDeclUnstamped" ((PVar "pub") (PVar "name") (PVar "dom") (PVar "axes") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "pub")) (EVar "name")) (EVar "dom")) (EVar "axes")) (EVar "OriginUnresolved")) (EVar "loc")))
(DTypeSig true "effAtomWith" (TyFun (TyCon "String") (TyFun (TyCon "EffParamTy") (TyCon "EffAtomTy"))))
(DFunDef false "effAtomWith" ((PVar "l") (PVar "p")) (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "l")) (fa "eatOrigin" (EVar "OriginUnresolved")) (fa "eatParam" (EVar "p")) (fa "eatLoc" (EVar "None")) (fa "eatPattern" (EVar "False")))))
(DTypeSig true "effAtomAt" (TyFun (TyCon "String") (TyFun (TyCon "EffParamTy") (TyFun (TyCon "Loc") (TyCon "EffAtomTy")))))
(DFunDef false "effAtomAt" ((PVar "l") (PVar "p") (PVar "loc")) (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "l")) (fa "eatOrigin" (EVar "OriginUnresolved")) (fa "eatParam" (EVar "p")) (fa "eatLoc" (EApp (EVar "Some") (EVar "loc"))) (fa "eatPattern" (EVar "False")))))
(DTypeSig true "effAtomSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffAtomTy") (TyCon "String"))))
(DFunDef false "effAtomSurface" ((PVar "esc") (PVar "a")) (EBinOp "++" (EFieldAccess (EVar "a") "eatLabel") (EApp (EApp (EVar "effParamSurface") (EVar "esc")) (EFieldAccess (EVar "a") "eatParam"))))
(DTypeSig true "binderDomainSurface" (TyFun (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "String")))
(DFunDef false "binderDomainSurface" ((PCon "Some" (PVar "a"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " @")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "eatLabel"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "patternMark") (EFieldAccess (EVar "a") "eatPattern")))) (ELit (LString ""))))
(DFunDef false "binderDomainSurface" ((PCon "None")) (ELit (LString "")))
(DTypeSig true "authTermSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffParamTy") (TyCon "String"))))
(DFunDef false "authTermSurface" (PWild (PCon "EPTop")) (ELit (LString "*")))
(DFunDef false "authTermSurface" ((PVar "esc") (PVar "p")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "effParamSurface") (EVar "esc")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "authTermsSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String"))))
(DFunDef false "authTermsSurface" ((PVar "esc") (PList (PVar "p"))) (EMatch (EVar "p") (arm (PCon "EPProduct" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "authTermSurface") (EVar "esc")) (EVar "p"))) (ELit (LString ")")))) (arm PWild () (EApp (EApp (EVar "authTermSurface") (EVar "esc")) (EVar "p")))))
(DFunDef false "authTermsSurface" ((PVar "esc") (PVar "ps")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "join") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "authTermSurface") (EVar "esc"))) (EVar "ps")))) (ELit (LString ")"))))
(DTypeSig true "ctorBindersSurface" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "String")))
(DFunDef false "ctorBindersSurface" ((PVar "binders")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "b")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EApp (EVar "snd") (EVar "b"))))) (ELit (LString ")"))))) (EVar "binders"))))
(DTypeSig true "ctorBindersSource" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "String")))
(DFunDef false "ctorBindersSource" ((PList)) (ELit (LString "")))
(DFunDef false "ctorBindersSource" ((PVar "binders")) (EBinOp "++" (EApp (EVar "ctorBindersSurface") (EVar "binders")) (ELit (LString " "))))
(DTypeSig true "effParamSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffParamTy") (TyCon "String"))))
(DFunDef false "effParamSurface" (PWild (PCon "EPTop")) (ELit (LString "")))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPLit" (PVar "s"))) (EBinOp "++" (ELit (LString " ")) (EApp (EVar "esc") (EVar "s"))))
(DFunDef false "effParamSurface" (PWild (PCon "EPName" (PVar "n"))) (EBinOp "++" (ELit (LString " ")) (EVar "n")))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPSet" (PVar "xs"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "effSetSurface") (EVar "esc")) (EVar "xs"))))
(DFunDef false "effParamSurface" (PWild (PCon "EPProduct" (PList))) (ELit (LString "")))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPProduct" (PVar "axes"))) (EBinOp "++" (ELit (LString " ")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "effAxisSurface") (EVar "esc")) (EApp (EVar "snd") (EVar "a"))))) (ELit (LString ""))))) (EVar "axes")))))
(DFunDef false "effParamSurface" ((PVar "esc") (PCon "EPIn" (PVar "l") PWild (PVar "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "esc") (EVar "s")))) (ELit (LString ""))))
(DTypeSig false "effAxisSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "EffParamTy") (TyCon "String"))))
(DFunDef false "effAxisSurface" ((PVar "esc") (PCon "EPLit" (PVar "s"))) (EApp (EVar "esc") (EVar "s")))
(DFunDef false "effAxisSurface" ((PVar "esc") (PCon "EPSet" (PVar "xs"))) (EApp (EApp (EVar "effSetSurface") (EVar "esc")) (EVar "xs")))
(DFunDef false "effAxisSurface" (PWild (PCon "EPName" (PVar "n"))) (EVar "n"))
(DFunDef false "effAxisSurface" (PWild (PCon "EPTop")) (ELit (LString "*")))
(DFunDef false "effAxisSurface" (PWild PWild) (ELit (LString "")))
(DTypeSig false "effSetSurface" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "effSetSurface" ((PVar "esc") (PVar "xs")) (EBinOp "++" (EBinOp "++" (ELit (LString "{")) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "esc")) (EVar "xs")))) (ELit (LString "}"))))
(DTypeSig true "tyConUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Ty"))))
(DFunDef false "tyConUnresolved" ((PVar "n") (PVar "l")) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "l")) (fa "tyConOrigin" (EVar "OriginUnresolved")))))
(DTypeSig true "tyConBuiltin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Ty"))))
(DFunDef false "tyConBuiltin" ((PVar "n") (PVar "l")) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "l")) (fa "tyConOrigin" (EVar "OriginBuiltin")))))
(DData Public "Constraint" () ((variant "Constraint" (ConNamed (field "constraintHead" (TyCon "String")) (field "constraintArgs" (TyApp (TyCon "List") (TyCon "Ty"))) (field "constraintOrigin" (TyCon "TyConOrigin")) (field "constraintLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "constraintUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Constraint")))))
(DFunDef false "constraintUnresolved" ((PVar "iface") (PVar "args") (PVar "loc")) (ERecordCreate "Constraint" ((fa "constraintHead" (EVar "iface")) (fa "constraintArgs" (EVar "args")) (fa "constraintOrigin" (EVar "OriginUnresolved")) (fa "constraintLoc" (EVar "loc")))))
(DData Public "KindAnn" () ((variant "KindType" (ConPos)) (variant "KindEffect" (ConPos)) (variant "KindAuthority" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "KindArrow" (ConPos (TyCon "KindAnn") (TyCon "KindAnn")))) ())
(DTypeSig true "kindAuthorityUnstamped" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "KindAnn")))))
(DFunDef false "kindAuthorityUnstamped" ((PVar "l") (PVar "pat") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "KindAuthority") (EVar "l")) (EVar "OriginUnresolved")) (EVar "pat")) (EVar "loc")))
(DTypeSig true "patternMark" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "patternMark" ((PCon "True")) (ELit (LString "*")))
(DFunDef false "patternMark" ((PCon "False")) (ELit (LString "")))
(DTypeSig true "kindAnnSource" (TyFun (TyCon "KindAnn") (TyCon "String")))
(DFunDef false "kindAnnSource" ((PCon "KindType")) (ELit (LString "Type")))
(DFunDef false "kindAnnSource" ((PCon "KindEffect")) (ELit (LString "Effect")))
(DFunDef false "kindAnnSource" ((PCon "KindAuthority" (PVar "l") PWild (PVar "pat") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Authority ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "patternMark") (EVar "pat")))) (ELit (LString ""))))
(DFunDef false "kindAnnSource" ((PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "kindAnnArg") (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "b")))) (ELit (LString ""))))
(DTypeSig true "qualifierSource" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String"))))
(DFunDef false "qualifierSource" ((PVar "esc") (PList (PCon "EPSet" (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString "@(")) (EApp (EApp (EVar "authTermsSurface") (EVar "esc")) (EListLit (EApp (EVar "EPSet") (EVar "xs"))))) (ELit (LString ")"))))
(DFunDef false "qualifierSource" ((PVar "esc") (PVar "ps")) (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "authTermsSurface") (EVar "esc")) (EVar "ps"))))
(DTypeSig true "effParamNames" (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "effParamNames" ((PCon "EPName" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "effParamNames" ((PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EVar "effParamNames") (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
(DFunDef false "effParamNames" ((POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig true "authTermNames" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "authTermNames" ((PVar "ps")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPName" (PVar "n")) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (EVar "ps")))
(DTypeSig true "qualTermLabels" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "qualTermLabels" ((PVar "ps")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPIn" (PVar "l") PWild PWild) () (EListLit (EVar "l"))) (arm PWild () (EListLit))))) (EVar "ps")))
(DTypeSig true "unlabelledTerm" (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))
(DFunDef false "unlabelledTerm" ((PCon "EPIn" PWild PWild (PVar "s"))) (EApp (EVar "EPLit") (EVar "s")))
(DFunDef false "unlabelledTerm" ((PVar "p")) (EVar "p"))
(DTypeSig false "kindAnnArg" (TyFun (TyCon "KindAnn") (TyCon "String")))
(DFunDef false "kindAnnArg" ((PAs "k" (PCon "KindArrow" PWild PWild))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")"))))
(DFunDef false "kindAnnArg" ((PVar "k")) (EApp (EVar "kindAnnSource") (EVar "k")))
(DTypeSig true "tyParamSource" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "String"))))
(DFunDef false "tyParamSource" ((PVar "p") (PCon "None")) (EVar "p"))
(DFunDef false "tyParamSource" ((PVar "p") (PCon "Some" (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")"))))
(DTypeSig true "tyParamSources" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tyParamSources" ((PList) PWild) (EListLit))
(DFunDef false "tyParamSources" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EBinOp "::" (EApp (EApp (EVar "tyParamSource") (EVar "p")) (EVar "k")) (EApp (EApp (EVar "tyParamSources") (EVar "ps")) (EVar "ks"))))
(DFunDef false "tyParamSources" ((PCons (PVar "p") (PVar "ps")) (PList)) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "tyParamSources") (EVar "ps")) (EListLit))))
(DTypeSig true "orElseLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "orElseLoc" ((PCon "Some" (PVar "l")) PWild) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "orElseLoc" ((PCon "None") (PVar "fallback")) (EVar "fallback"))
(DTypeSig true "mapRowAtomLocs" (TyFun (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mapRowAtomLocs" ((PVar "f") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EMethodRef "map") (ELam ((PVar "atom")) (ERecordUpdate (EVar "atom") ((fa "eatLoc" (EApp (EVar "f") (EVar "atom"))))))) (EVar "atoms"))) (EVar "tails")) (EVar "t")))
(DFunDef false "mapRowAtomLocs" ((PVar "f") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EMethodRef "map") (ELam ((PVar "atom")) (ERecordUpdate (EVar "atom") ((fa "eatLoc" (EApp (EVar "f") (EVar "atom"))))))) (EVar "atoms"))) (EVar "tails")) (EVar "l")))
(DFunDef false "mapRowAtomLocs" (PWild (PAs "t" (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyAuth" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyConstrained" PWild PWild)))) (EVar "t"))
(DTypeSig true "locateTyAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "locateTyAt" ((PCon "None") (PVar "ty")) (EVar "ty"))
(DFunDef false "locateTyAt" ((PVar "loc") (PVar "ty")) (EBlock (DoLet false true (PVar "fill") (ELam ((PVar "own")) (EApp (EApp (EVar "orElseLoc") (EVar "own")) (EVar "loc")))) (DoLet false true (PVar "located") (ELam ((PVar "t")) (EApp (EApp (EVar "mapRowAtomLocs") (ELam ((PVar "atom")) (EApp (EVar "fill") (EFieldAccess (EVar "atom") "eatLoc")))) (EApp (EApp (EVar "tyWithLoc") (EVar "fill")) (EVar "t"))))) (DoExpr (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EVar "located") (EVar "t")) (EVar "True")))) (EVar "ty"))))))
(DTypeSig true "tyWithLoc" (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "tyWithLoc" ((PVar "f") (PAs "t" (PRec "TyCon" ((rf "tyConLoc" (PVar "loc"))) false))) (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConLoc" (EApp (EVar "f") (EVar "loc"))))))
(DFunDef false "tyWithLoc" ((PVar "f") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyRow") (EVar "atoms")) (EVar "tails")) (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "tyWithLoc" ((PVar "f") (PCon "TyAuth" (PVar "p") (PVar "loc"))) (EApp (EApp (EVar "TyAuth") (EVar "p")) (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "tyWithLoc" ((PVar "f") (PCon "TyQual" (PVar "t") (PVar "names") (PVar "loc"))) (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "names")) (EApp (EVar "f") (EVar "loc"))))
(DFunDef false "tyWithLoc" (PWild (PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyConstrained" PWild PWild)))) (EVar "t"))
(DTypeSig true "constraintTakesSlot" (TyFun (TyCon "Constraint") (TyCon "Bool")))
(DFunDef false "constraintTakesSlot" ((PVar "c")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "c") "constraintArgs"))))
(DTypeSig true "methodLevelConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "methodLevelConstraints" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "constraintTakesSlot")) (EVar "cs")) (EApp (EVar "methodLevelConstraints") (EVar "t"))))
(DFunDef false "methodLevelConstraints" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodLevelConstraints") (EVar "t")))
(DFunDef false "methodLevelConstraints" (PWild) (EListLit))
(DTypeSig true "firstTyLoc" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstTyLoc" ((PRec "TyCon" ((rf "tyConLoc" (PVar "loc"))) false)) (EVar "loc"))
(DFunDef false "firstTyLoc" ((PCon "TyVar" PWild)) (EVar "None"))
(DFunDef false "firstTyLoc" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "f"))) (EApp (EVar "firstTyLoc") (EVar "x"))))
(DFunDef false "firstTyLoc" ((PCon "TyFun" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "f"))) (EApp (EVar "firstTyLoc") (EVar "x"))))
(DFunDef false "firstTyLoc" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "firstTyLocList") (EVar "ts")))
(DFunDef false "firstTyLoc" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EApp (EApp (EVar "firstTyLocBy") (ELam ((PVar "atom")) (EFieldAccess (EVar "atom") "eatLoc"))) (EVar "atoms"))))
(DFunDef false "firstTyLoc" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "firstTyLoc") (EVar "t")))
(DFunDef false "firstTyLoc" ((PCon "TyQual" (PVar "t") PWild (PVar "l"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "l")))
(DFunDef false "firstTyLoc" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "firstTyLoc") (EVar "t")))
(DFunDef false "firstTyLoc" ((PCon "TyRow" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "firstTyLoc" ((PCon "TyAuth" PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "firstTyLocList" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstTyLocList" () (EApp (EVar "firstTyLocBy") (EVar "firstTyLoc")))
(DTypeSig false "firstTyLocBy" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "firstTyLocBy" (PWild (PList)) (EVar "None"))
(DFunDef false "firstTyLocBy" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EVar "firstTyLocBy") (EVar "f")) (EVar "rest"))))
(DData Public "Route" () ((variant "RNone" (ConPos)) (variant "RKey" (ConPos (TyCon "RouteId") (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))) (variant "RDict" (ConPos (TyCon "String"))) (variant "RDictFwd" (ConPos (TyCon "String"))) (variant "RScalar" (ConPos (TyCon "String"))) (variant "RProj" (ConPos (TyCon "Route") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DData Public "RouteId" () ((variant "RouteId" (ConPos (TyCon "String")))) ())
(DTypeSig true "fixedWidthMask" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "fixedWidthMask" ((PLit (LString "U8"))) (EApp (EVar "Some") (ELit (LInt 255))))
(DFunDef false "fixedWidthMask" ((PLit (LString "U16"))) (EApp (EVar "Some") (ELit (LInt 65535))))
(DFunDef false "fixedWidthMask" ((PLit (LString "U32"))) (EApp (EVar "Some") (ELit (LInt 4294967295))))
(DFunDef false "fixedWidthMask" (PWild) (EVar "None"))
(DTypeSig true "isFixedWidthHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isFixedWidthHead" ((PVar "h")) (EApp (EVar "isSome") (EApp (EVar "fixedWidthMask") (EVar "h"))))
(DTypeSig true "negateLiteral" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "negateLiteral" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "intMinBound")) (EVar "n") (EBinOp "-" (ELit (LInt 0)) (EVar "n"))))
(DTypeSig true "isU64Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isU64Head" ((PVar "h")) (EBinOp "==" (EVar "h") (ELit (LString "U64"))))
(DTypeSig true "isUnsignedHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUnsignedHead" ((PVar "h")) (EBinOp "||" (EApp (EVar "isFixedWidthHead") (EVar "h")) (EApp (EVar "isU64Head") (EVar "h"))))
(DTypeSig true "isI32Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isI32Head" ((PVar "h")) (EBinOp "==" (EVar "h") (ELit (LString "I32"))))
(DTypeSig true "isI64Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isI64Head" ((PVar "h")) (EBinOp "==" (EVar "h") (ELit (LString "I64"))))
(DTypeSig true "isBoxed64Head" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBoxed64Head" ((PVar "h")) (EBinOp "||" (EApp (EVar "isU64Head") (EVar "h")) (EApp (EVar "isI64Head") (EVar "h"))))
(DTypeSig true "isTaggedFixedHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTaggedFixedHead" ((PVar "h")) (EBinOp "||" (EApp (EVar "isFixedWidthHead") (EVar "h")) (EApp (EVar "isI32Head") (EVar "h"))))
(DTypeSig true "isFixedIntHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isFixedIntHead" ((PVar "h")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUnsignedHead") (EVar "h")) (EApp (EVar "isI32Head") (EVar "h"))) (EApp (EVar "isI64Head") (EVar "h"))))
(DTypeSig true "taggedFixedRange" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "taggedFixedRange" ((PLit (LString "I32"))) (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 2147483648))) (ELit (LInt 2147483647)))))
(DFunDef false "taggedFixedRange" ((PVar "h")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mask")) (ETuple (ELit (LInt 0)) (EVar "mask")))) (EApp (EVar "fixedWidthMask") (EVar "h"))))
(DTypeSig true "intMinLiteralMsg" (TyCon "String"))
(DFunDef false "intMinLiteralMsg" () (ELit (LString "integer literal too large for Int (max 4611686018427387903)")))
(DTypeSig true "intMinLiteralHelp" (TyCon "String"))
(DFunDef false "intMinLiteralHelp" () (ELit (LString "`Int` is 63-bit, spanning [-4611686018427387904, 4611686018427387903]; 4611686018427387904 fits only as the negative -4611686018427387904, so write it with its `-`")))
(DData Public "EvId" () ((variant "EvId" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "unminted" (TyCon "EvId"))
(DFunDef false "unminted" () (EApp (EApp (EVar "EvId") (ELit (LString ""))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "isUnminted" (TyFun (TyCon "EvId") (TyCon "Bool")))
(DFunDef false "isUnminted" ((PCon "EvId" PWild (PVar "n"))) (EBinOp "<" (EVar "n") (ELit (LInt 0))))
(DData Public "OpPlace" () ((variant "OpPlace" (ConPos (TyCon "Loc") (TyCon "EvId")))) ())
(DTypeSig true "unwrittenOp" (TyCon "OpPlace"))
(DFunDef false "unwrittenOp" () (EApp (EApp (EVar "OpPlace") (EVar "noDeclLoc")) (EVar "unminted")))
(DData Public "BinderId" () ((variant "BinderId" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "BinderId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BinderId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "BinderId" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "BinderId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "BinderId" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "BinderId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "NameRef" () ((variant "Local" (ConPos (TyCon "BinderId"))) (variant "Global" (ConPos (TyCon "Ident")))) ())
(DImpl true "Eq" ((TyCon "NameRef")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Local" (PVar "$der$a0")) (PCon "Local" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Global" (PVar "$der$a0")) (PCon "Global" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameRef")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Local" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Local ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Global" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Global ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "noBinderId" (TyCon "BinderId"))
(DFunDef false "noBinderId" () (EApp (EApp (EVar "BinderId") (ELit (LString ""))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DData Public "EvVal" () ((variant "EvOne" (ConPos (TyCon "Route"))) (variant "EvMany" (ConPos (TyApp (TyCon "List") (TyCon "Route")))) (variant "EvMethod" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))) (variant "EvLit" (ConPos (TyApp (TyCon "Option") (TyCon "Float")) (TyCon "Route"))) (variant "EvHead" (ConPos (TyCon "String")))) ())
(DData Public "EvEntry" () ((variant "EvEntry" (ConPos (TyCon "EvId") (TyCon "EvVal")))) ())
(DTypeAlias true "EvTable" () (TyApp (TyCon "List") (TyCon "EvEntry")))
(DData Public "Addr" () ((variant "ALocal" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "AGlobal" (ConPos))) ())
(DData Public "Pat" () ((variant "PVar" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId"))) (variant "PWild" (ConPos)) (variant "PLit" (ConPos (TyCon "Lit"))) (variant "PCon" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PCons" (ConPos (TyCon "Pat") (TyCon "Pat"))) (variant "PTuple" (ConPos (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PList" (ConPos (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PAs" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId") (TyCon "Pat"))) (variant "POr" (ConPos (TyApp (TyCon "List") (TyCon "Pat")))) (variant "PRng" (ConPos (TyCon "Lit") (TyCon "Lit") (TyCon "Bool"))) (variant "PRec" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool"))) (variant "PAnn" (ConPos (TyCon "Pat") (TyCon "Ty"))) (variant "PLoc" (ConPos (TyCon "Loc") (TyCon "Pat")))) ())
(DData Public "RecPatField" () ((variant "RecPatField" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId") (TyApp (TyCon "Option") (TyCon "Pat"))))) ())
(DData Public "Guard" () ((variant "GBool" (ConPos (TyCon "Expr"))) (variant "GBind" (ConPos (TyCon "Pat") (TyCon "Expr")))) ())
(DData Public "Arm" () ((variant "Arm" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Expr")))) ())
(DData Public "DoStmt" () ((variant "DoExpr" (ConPos (TyCon "Expr"))) (variant "DoBind" (ConPos (TyCon "Pat") (TyCon "Expr"))) (variant "DoLet" (ConPos (TyCon "Bool") (TyCon "Bool") (TyCon "Pat") (TyCon "Expr") (TyCon "Loc"))) (variant "DoAssign" (ConPos (TyCon "String") (TyCon "Expr")))) ())
(DData Public "InterpPart" () ((variant "InterpStr" (ConPos (TyCon "String"))) (variant "InterpExpr" (ConPos (TyCon "Expr")))) ())
(DData Public "GuardArm" () ((variant "GuardArm" (ConPos (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Expr")))) ())
(DData Public "FieldAssign" () ((variant "FieldAssign" (ConPos (TyCon "String") (TyCon "Expr")))) ())
(DData Public "Section" () ((variant "SecBare" (ConPos (TyCon "String") (TyCon "Loc"))) (variant "SecRight" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "Loc"))) (variant "SecLeft" (ConPos (TyCon "Expr") (TyCon "String") (TyCon "Loc")))) ())
(DData Public "FunClause" () ((variant "FunClause" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) ())
(DData Public "LetBind" () ((variant "LetBind" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Loc") (TyCon "BinderId")))) ())
(DData Public "Expr" () ((variant "ELit" (ConPos (TyCon "Lit"))) (variant "EVar" (ConPos (TyCon "String"))) (variant "EApp" (ConPos (TyCon "Expr") (TyCon "Expr"))) (variant "ELam" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (variant "ELet" (ConPos (TyCon "Loc") (TyCon "Bool") (TyCon "Pat") (TyCon "Expr") (TyCon "Expr"))) (variant "EMatch" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Arm")))) (variant "EIf" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Expr"))) (variant "EBinOp" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "Expr") (TyCon "OpPlace"))) (variant "EUnOp" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "OpPlace"))) (variant "EInfix" (ConPos (TyCon "String") (TyCon "Expr") (TyCon "Expr"))) (variant "EFieldAccess" (ConPos (TyCon "Expr") (TyCon "String") (TyCon "EvId"))) (variant "ETuple" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EListLit" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EArrayLit" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "ERangeList" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Bool"))) (variant "ERangeArray" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Bool"))) (variant "ESlice" (ConPos (TyCon "Expr") (TyCon "Expr") (TyCon "Expr") (TyCon "Bool"))) (variant "ELetGroup" (ConPos (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Expr"))) (variant "ESection" (ConPos (TyCon "Section"))) (variant "EIndex" (ConPos (TyCon "Expr") (TyCon "Expr"))) (variant "EAnnot" (ConPos (TyCon "Expr") (TyCon "Ty"))) (variant "EHeadAnnot" (ConPos (TyCon "Expr") (TyCon "Ty"))) (variant "EBlock" (ConPos (TyApp (TyCon "List") (TyCon "DoStmt")))) (variant "EDo" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "DoStmt")))) (variant "EStringInterp" (ConPos (TyApp (TyCon "List") (TyCon "InterpPart")))) (variant "EGuards" (ConPos (TyApp (TyCon "List") (TyCon "GuardArm")))) (variant "ERecordCreate" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyApp (TyCon "List") (TyCon "FieldAssign")))) (variant "ERecordUpdate" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "EvId"))) (variant "EVariantUpdate" (ConPos (TyCon "String") (TyCon "TyConOrigin") (TyCon "Expr") (TyApp (TyCon "List") (TyCon "FieldAssign")))) (variant "EMapLit" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))))) (variant "ESetLit" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EAsPat" (ConPos (TyCon "String") (TyCon "Expr"))) (variant "EOrPat" (ConPos (TyApp (TyCon "List") (TyCon "Expr")))) (variant "EMethodRef" (ConPos (TyCon "String"))) (variant "EDictApp" (ConPos (TyCon "String"))) (variant "EVarAt" (ConPos (TyCon "String") (TyCon "Addr"))) (variant "ERef" (ConPos (TyCon "String") (TyCon "NameRef"))) (variant "EMethodAt" (ConPos (TyCon "String") (TyCon "NameRef") (TyCon "EvId"))) (variant "EDictAt" (ConPos (TyCon "String") (TyCon "NameRef") (TyCon "EvId"))) (variant "ELoc" (ConPos (TyCon "Loc") (TyCon "Expr"))) (variant "EDoOrigin" (ConPos (TyCon "Loc") (TyCon "Expr"))) (variant "ENumLit" (ConPos (TyCon "Int") (TyCon "EvId") (TyCon "String"))) (variant "EWideLit" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "EvId") (TyCon "String")))) ())
(DData Public "UseMember" () ((variant "UseMember" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DData Public "UsePath" () ((variant "UseName" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "UseGroup" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "UseMember")))) (variant "UseWild" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "UseAlias" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) ())
(DTypeSig true "useMemberOrigin" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "useMemberOrigin" ((PCon "UseMember" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "useMemberAlias" (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "useMemberAlias" ((PCon "UseMember" PWild PWild PWild (PVar "alias"))) (EVar "alias"))
(DTypeSig true "useMemberLoc" (TyFun (TyCon "UseMember") (TyCon "Loc")))
(DFunDef false "useMemberLoc" ((PCon "UseMember" PWild PWild (PVar "loc") PWild)) (EVar "loc"))
(DTypeSig true "useMemberLocal" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "useMemberLocal" ((PCon "UseMember" (PVar "n") PWild PWild (PVar "alias"))) (EApp (EApp (EVar "optionOr") (EVar "n")) (EVar "alias")))
(DTypeSig true "qualifiedLocal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifiedLocal" ((PVar "alias") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "preludeAlias" (TyCon "String"))
(DFunDef false "preludeAlias" () (ELit (LString "$core")))
(DTypeSig true "guardMissName" (TyCon "String"))
(DFunDef false "guardMissName" () (ELit (LString "$guard$miss")))
(DTypeSig true "guardMiss" (TyCon "Pat"))
(DFunDef false "guardMiss" () (EApp (EApp (EApp (EVar "PVar") (EVar "guardMissName")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))
(DTypeSig true "preludeQualified" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeQualified" ((PVar "n")) (EApp (EApp (EVar "qualifiedLocal") (EVar "preludeAlias")) (EVar "n")))
(DTypeSig true "isPreludeSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPreludeSpelling" ((PVar "name") (PVar "spelling")) (EBinOp "||" (EBinOp "==" (EVar "spelling") (EVar "name")) (EBinOp "==" (EVar "spelling") (EApp (EVar "preludeQualified") (EVar "name")))))
(DData Public "PropParam" () ((variant "PropParam" (ConPos (TyCon "String") (TyCon "Loc") (TyCon "BinderId") (TyCon "Ty")))) ())
(DData Public "MethodDefault" () ((variant "MethodDefault" (ConPos (TyApp (TyCon "List") (TyCon "FunClause"))))) ())
(DData Public "IfaceMethod" () ((variant "IfaceMethod" (ConPos (TyCon "String") (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "Super" () ((variant "Super" (ConNamed (field "superHead" (TyCon "String")) (field "superParams" (TyApp (TyCon "List") (TyCon "String"))) (field "superOrigin" (TyCon "TyConOrigin")) (field "superLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "Require" () ((variant "Require" (ConNamed (field "requireHead" (TyCon "String")) (field "requireArgs" (TyApp (TyCon "List") (TyCon "Ty"))) (field "requireOrigin" (TyCon "TyConOrigin")) (field "requireLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "superUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Super")))))
(DFunDef false "superUnresolved" ((PVar "iface") (PVar "params") (PVar "loc")) (ERecordCreate "Super" ((fa "superHead" (EVar "iface")) (fa "superParams" (EVar "params")) (fa "superOrigin" (EVar "OriginUnresolved")) (fa "superLoc" (EVar "loc")))))
(DTypeSig true "requireUnresolved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Require")))))
(DFunDef false "requireUnresolved" ((PVar "iface") (PVar "args") (PVar "loc")) (ERecordCreate "Require" ((fa "requireHead" (EVar "iface")) (fa "requireArgs" (EVar "args")) (fa "requireOrigin" (EVar "OriginUnresolved")) (fa "requireLoc" (EVar "loc")))))
(DData Public "ImplMethod" () ((variant "ImplMethod" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) ())
(DData Public "DataVis" () ((variant "VisPrivate" (ConPos)) (variant "VisAbstract" (ConPos)) (variant "VisPublic" (ConPos))) ())
(DData Public "Field" () ((variant "Field" (ConPos (TyCon "String") (TyCon "Ty")))) ())
(DData Public "ConPayload" () ((variant "ConPos" (ConPos (TyApp (TyCon "List") (TyCon "Ty")))) (variant "ConNamed" (ConPos (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Bool")))) ())
(DData Public "Variant" () ((variant "Variant" (ConPos (TyCon "String") (TyCon "ConPayload")))) ())
(DData Public "Attr" () ((variant "AttrDeprecated" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "AttrInline" (ConPos)) (variant "AttrMustUse" (ConPos)) (variant "AttrNoInline" (ConPos))) ())
(DData Public "ImplSource" () ((variant "WrittenImpl" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DerivedImpl" (ConPos (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DImpl true "Eq" ((TyCon "ImplSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WrittenImpl" (PVar "$der$a0")) (PCon "WrittenImpl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DerivedImpl" (PVar "$der$a0")) (PCon "DerivedImpl" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "implIfaceLoc" (TyFun (TyCon "ImplSource") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "implIfaceLoc" ((PCon "WrittenImpl" (PVar "loc"))) (EVar "loc"))
(DFunDef false "implIfaceLoc" ((PCon "DerivedImpl" PWild)) (EVar "None"))
(DData Public "DeriveRef" () ((variant "DeriveRef" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DTypeSig true "deriveRefName" (TyFun (TyCon "DeriveRef") (TyCon "String")))
(DFunDef false "deriveRefName" ((PCon "DeriveRef" (PVar "n") PWild)) (EVar "n"))
(DData Public "ExternDecl" () ((variant "ExternDecl" (ConNamed (field "edPub" (TyCon "Bool")) (field "edName" (TyCon "String")) (field "edTy" (TyCon "Ty")) (field "edLoc" (TyCon "Loc")) (field "edBinds" (TyApp (TyCon "List") (TyCon "ExternBind")))))) ())
(DData Public "ExternBind" () ((variant "ExternBind" (ConNamed (field "ebHost" (TyCon "String")) (field "ebSymbol" (TyCon "String")) (field "ebLoc" (TyCon "Loc"))))) ())
(DTypeSig true "declaredRecordFieldOrders" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declaredRecordFieldOrders" ((PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "recordFieldOrders")) (EVar "decls")))
(DTypeSig false "recordFieldOrders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recordFieldOrders" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldOrder")) (EVar "variants")))
(DFunDef false "recordFieldOrders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "recordFieldOrders") (EVar "d")))
(DFunDef false "recordFieldOrders" (PWild) (EListLit))
(DTypeSig true "variantFieldOrder" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "variantFieldOrder" ((PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fs") PWild))) (EListLit (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "fieldName")) (EVar "fs")))))
(DFunDef false "variantFieldOrder" (PWild) (EListLit))
(DTypeSig true "externDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ExternDecl"))))
(DFunDef false "externDecls" ((PList)) (EListLit))
(DFunDef false "externDecls" ((PCons (PCon "DExtern" (PVar "d")) (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EVar "externDecls") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "externDecls") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDecls") (EVar "rest")))
(DTypeSig true "externBindings" (TyFun (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "ExternBind"))))
(DFunDef false "externBindings" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "edBinds") (arm (PList) () (EListLit (ERecordCreate "ExternBind" ((fa "ebHost" (ELit (LString "c"))) (fa "ebSymbol" (EFieldAccess (EVar "d") "edName")) (fa "ebLoc" (EFieldAccess (EVar "d") "edLoc")))))) (arm (PVar "bs") () (EVar "bs"))))
(DTypeSig true "hostSymbol" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "hostSymbol" (PWild (PList)) (EVar "None"))
(DFunDef false "hostSymbol" ((PVar "host") (PCons (PTuple (PVar "h") (PVar "sym")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "h") (EVar "host")) (EApp (EVar "Some") (EVar "sym")) (EIf (EVar "otherwise") (EApp (EApp (EVar "hostSymbol") (EVar "host")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "hostRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "hostRows" (PWild (PList)) (EListLit))
(DFunDef false "hostRows" ((PVar "host") (PCons (PTuple (PVar "n") (PTuple (PVar "binds") (PVar "sig"))) (PVar "rest"))) (EMatch (EApp (EApp (EVar "hostSymbol") (EVar "host")) (EVar "binds")) (arm (PCon "Some" (PVar "sym")) () (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "sym") (EVar "sig"))) (EApp (EApp (EVar "hostRows") (EVar "host")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "hostRows") (EVar "host")) (EVar "rest")))))
(DData Public "Decl" () ((variant "DTypeSig" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "Ty") (TyCon "Loc"))) (variant "DExtern" (ConPos (TyCon "ExternDecl"))) (variant "DFunDef" (ConPos (TyCon "Bool") (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc") (TyCon "BinderId"))) (variant "DData" (ConNamed (field "dataVis" (TyCon "DataVis")) (field "dataName" (TyCon "String")) (field "dataParams" (TyApp (TyCon "List") (TyCon "String"))) (field "dataParamKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "dataCtors" (TyApp (TyCon "List") (TyCon "Variant"))) (field "dataCtorBinders" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))) (field "dataDerives" (TyApp (TyCon "List") (TyCon "DeriveRef"))) (field "dataOrigin" (TyCon "TyConOrigin")) (field "dataExtern" (TyCon "Bool")) (field "dataNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "dataCtorLocs" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc")))))) (variant "DUse" (ConPos (TyCon "Bool") (TyCon "UsePath") (TyCon "Loc"))) (variant "DEffect" (ConPos (TyCon "Bool") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "DProp" (ConPos (TyCon "Bool") (TyCon "String") (TyApp (TyCon "List") (TyCon "PropParam")) (TyCon "Loc") (TyCon "Expr"))) (variant "DTest" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "Loc") (TyCon "Expr"))) (variant "DInterface" (ConNamed (field "pub" (TyCon "Bool")) (field "def" (TyCon "Bool")) (field "name" (TyCon "String")) (field "typarams" (TyApp (TyCon "List") (TyCon "String"))) (field "typaramKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "supers" (TyApp (TyCon "List") (TyCon "Super"))) (field "methods" (TyApp (TyCon "List") (TyCon "IfaceMethod"))) (field "ifaceOrigin" (TyCon "TyConOrigin")) (field "ifaceNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))))) (variant "DImpl" (ConNamed (field "pub" (TyCon "Bool")) (field "iface" (TyCon "String")) (field "tys" (TyApp (TyCon "List") (TyCon "Ty"))) (field "reqs" (TyApp (TyCon "List") (TyCon "Require"))) (field "methods" (TyApp (TyCon "List") (TyCon "ImplMethod"))) (field "implOrigin" (TyCon "TyConOrigin")) (field "implSource" (TyCon "ImplSource")))) (variant "DTypeAlias" (ConNamed (field "tyAliasPub" (TyCon "Bool")) (field "tyAliasName" (TyCon "String")) (field "tyAliasParams" (TyApp (TyCon "List") (TyCon "String"))) (field "tyAliasParamKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "tyAliasRhs" (TyCon "Ty")) (field "tyAliasOrigin" (TyCon "TyConOrigin")) (field "tyAliasNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))))) (variant "DNewtype" (ConNamed (field "newtypePub" (TyCon "Bool")) (field "newtypeName" (TyCon "String")) (field "newtypeParams" (TyApp (TyCon "List") (TyCon "String"))) (field "newtypeParamKinds" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (field "newtypeCtor" (TyCon "String")) (field "newtypeCtorBinders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (field "newtypeFieldTy" (TyCon "Ty")) (field "newtypeDerives" (TyApp (TyCon "List") (TyCon "DeriveRef"))) (field "newtypeOrigin" (TyCon "TyConOrigin")) (field "newtypeNameLoc" (TyApp (TyCon "Option") (TyCon "Loc"))))) (variant "DLetGroup" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LetBind")))) (variant "DAttrib" (ConPos (TyApp (TyCon "List") (TyCon "Attr")) (TyCon "Decl")))) ())
(DTypeSig true "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bareDecl") (EVar "d")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig true "declAttrs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Attr"))))
(DFunDef false "declAttrs" ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EBinOp "++" (EVar "attrs") (EApp (EVar "declAttrs") (EVar "d"))))
(DFunDef false "declAttrs" (PWild) (EListLit))
(DTypeSig true "injectIntoLast" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "injectIntoLast" (PWild (PList)) (EListLit))
(DFunDef false "injectIntoLast" ((PVar "extra") (PList (PTuple (PVar "mid") (PVar "decls")))) (EListLit (ETuple (EVar "mid") (EBinOp "++" (EVar "decls") (EVar "extra")))))
(DFunDef false "injectIntoLast" ((PVar "extra") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "injectIntoLast") (EVar "extra")) (EVar "rest"))))
(DTypeSig true "dDataUnresolved" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Decl")))))))))
(DFunDef false "dDataUnresolved" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives")) (ERecordCreate "DData" ((fa "dataVis" (EVar "vis")) (fa "dataName" (EVar "n")) (fa "dataParams" (EVar "params")) (fa "dataParamKinds" (EVar "kinds")) (fa "dataCtors" (EVar "variants")) (fa "dataCtorBinders" (EVar "binders")) (fa "dataDerives" (EVar "derives")) (fa "dataOrigin" (EVar "OriginUnresolved")) (fa "dataExtern" (EVar "False")) (fa "dataNameLoc" (EVar "None")) (fa "dataCtorLocs" (EListLit)))))
(DTypeSig true "externDataUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Decl"))))))
(DFunDef false "externDataUnresolved" ((PVar "pub") (PVar "n") (PVar "params") (PVar "kinds")) (ERecordCreate "DData" ((fa "dataVis" (EIf (EVar "pub") (EVar "VisAbstract") (EVar "VisPrivate"))) (fa "dataName" (EVar "n")) (fa "dataParams" (EVar "params")) (fa "dataParamKinds" (EVar "kinds")) (fa "dataCtors" (EListLit)) (fa "dataCtorBinders" (EListLit)) (fa "dataDerives" (EListLit)) (fa "dataOrigin" (EVar "OriginUnresolved")) (fa "dataExtern" (EVar "True")) (fa "dataNameLoc" (EVar "None")) (fa "dataCtorLocs" (EListLit)))))
(DTypeSig true "dTypeAliasUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "Ty") (TyCon "Decl")))))))
(DFunDef false "dTypeAliasUnresolved" ((PVar "pub") (PVar "n") (PVar "params") (PVar "kinds") (PVar "rhs")) (ERecordCreate "DTypeAlias" ((fa "tyAliasPub" (EVar "pub")) (fa "tyAliasName" (EVar "n")) (fa "tyAliasParams" (EVar "params")) (fa "tyAliasParamKinds" (EVar "kinds")) (fa "tyAliasRhs" (EVar "rhs")) (fa "tyAliasOrigin" (EVar "OriginUnresolved")) (fa "tyAliasNameLoc" (EVar "None")))))
(DTypeSig true "dInterfaceUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Decl")))))))))
(DFunDef false "dInterfaceUnresolved" ((PVar "pub") (PVar "isDefault") (PVar "n") (PVar "typarams") (PVar "kinds") (PVar "supers") (PVar "methods")) (ERecordCreate "DInterface" ((fa "pub" (EVar "pub")) (fa "def" (EVar "isDefault")) (fa "name" (EVar "n")) (fa "typarams" (EVar "typarams")) (fa "typaramKinds" (EVar "kinds")) (fa "supers" (EVar "supers")) (fa "methods" (EVar "methods")) (fa "ifaceOrigin" (EVar "OriginUnresolved")) (fa "ifaceNameLoc" (EVar "None")))))
(DTypeSig true "dImplUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Decl")))))))
(DFunDef false "dImplUnresolved" ((PVar "pub") (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "methods")) (ERecordCreate "DImpl" ((fa "pub" (EVar "pub")) (fa "iface" (EVar "iface")) (fa "tys" (EVar "tys")) (fa "reqs" (EVar "reqs")) (fa "methods" (EVar "methods")) (fa "implOrigin" (EVar "OriginUnresolved")) (fa "implSource" (EApp (EVar "WrittenImpl") (EVar "None"))))))
(DTypeSig true "dNewtypeUnresolved" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Decl"))))))))))
(DFunDef false "dNewtypeUnresolved" ((PVar "pub") (PVar "n") (PVar "params") (PVar "kinds") (PVar "con") (PVar "binders") (PVar "fty") (PVar "derives")) (ERecordCreate "DNewtype" ((fa "newtypePub" (EVar "pub")) (fa "newtypeName" (EVar "n")) (fa "newtypeParams" (EVar "params")) (fa "newtypeParamKinds" (EVar "kinds")) (fa "newtypeCtor" (EVar "con")) (fa "newtypeCtorBinders" (EVar "binders")) (fa "newtypeFieldTy" (EVar "fty")) (fa "newtypeDerives" (EVar "derives")) (fa "newtypeOrigin" (EVar "OriginUnresolved")) (fa "newtypeNameLoc" (EVar "None")))))
(DTypeSig true "setDeclNameLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DNewtype" ((rf "newtypeName" PWild)) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild)) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "ifaceNameLoc" (EApp (EVar "Some") (EVar "l"))))))
(DFunDef false "setDeclNameLoc" ((PVar "l") (PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "implSource" (EApp (EVar "WrittenImpl") (EApp (EVar "Some") (EVar "l")))))))
(DFunDef false "setDeclNameLoc" (PWild (PVar "d")) (EVar "d"))
(DTypeSig true "setDataCtorLocs" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "setDataCtorLocs" ((PVar "locs") (PAs "d" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtorLocs" (EVar "locs")))))
(DFunDef false "setDataCtorLocs" (PWild (PVar "d")) (EVar "d"))
(DTypeSig true "declNameLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "declNameLoc" ((PRec "DData" ((rf "dataNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PRec "DNewtype" ((rf "newtypeNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PRec "DTypeAlias" ((rf "tyAliasNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PRec "DInterface" ((rf "ifaceNameLoc" (PVar "l"))) false)) (EVar "l"))
(DFunDef false "declNameLoc" ((PCon "DEffect" PWild PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "declNameLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declNameLoc") (EVar "d")))
(DFunDef false "declNameLoc" (PWild) (EVar "None"))
(DTypeSig true "mapTyFull" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "mapTyFull" ((PVar "f") (PVar "ty")) (EBlock (DoLet false false (PTuple (PVar "ty1") (PVar "c1")) (EApp (EApp (EVar "mapTyKids") (EVar "f")) (EVar "ty"))) (DoLet false false (PTuple (PVar "ty2") (PVar "c2")) (EApp (EVar "f") (EVar "ty1"))) (DoExpr (ETuple (EVar "ty2") (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapTyKids" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "mapTyKids" (PWild (PAs "t" (PRec "TyCon" ((rf "tyConName" PWild)) false))) (ETuple (EVar "t") (EVar "False")))
(DFunDef false "mapTyKids" (PWild (PCon "TyVar" (PVar "n"))) (ETuple (EApp (EVar "TyVar") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "TyApp") (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyTuple" (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "ts2") (PVar "c")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "ts2")) (EVar "c")))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tail")) (EVar "t2")) (EVar "c")))))
(DFunDef false "mapTyKids" (PWild (PCon "TyRow" (PVar "es") (PVar "tail") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "tail")) (EVar "l")) (EVar "False")))
(DFunDef false "mapTyKids" (PWild (PCon "TyAuth" (PVar "p") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "l")) (EVar "False")))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t2")) (EVar "d")) (EVar "c")))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t2")) (EVar "ns")) (EVar "l")) (EVar "c")))))
(DFunDef false "mapTyKids" ((PVar "f") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "cs2") (PVar "cc")) (EApp (EApp (EVar "mapConstraintsB") (EVar "f")) (EVar "cs"))) (DoLet false false (PTuple (PVar "t2") (PVar "ct")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "TyConstrained") (EVar "cs2")) (EVar "t2")) (EBinOp "||" (EVar "cc") (EVar "ct"))))))
(DTypeSig false "mapTyListB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))
(DFunDef false "mapTyListB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapTyListB" ((PVar "f") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "ts2") (PVar "c2")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "ts"))) (DoExpr (ETuple (EBinOp "::" (EVar "t2") (EVar "ts2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapConstraintsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyTuple (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Bool")))))
(DFunDef false "mapConstraintsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapConstraintsB" ((PVar "f") (PCons (PAs "c" (PRec "Constraint" ((rf "constraintArgs" (PVar "tys"))) false)) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c1")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapConstraintsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintArgs" (EVar "tys2")))) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapTyInDecl" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") (PVar "site"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "pub")) (EVar "n")) (EVar "t2")) (EVar "site")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DExtern" (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EFieldAccess (EVar "d") "edTy"))) (DoExpr (ETuple (EApp (EVar "DExtern") (ERecordUpdate (EVar "d") ((fa "edTy" (EVar "t2"))))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") (PVar "bid"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "e2")) (EVar "site")) (EVar "bid")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DData" ((rf "dataCtors" None)) false))) (EBlock (DoLet false false (PTuple (PVar "vs2") (PVar "c")) (EApp (EApp (EVar "mapVariantsB") (EVar "f")) (EVar "dataCtors"))) (DoExpr (ETuple (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EVar "vs2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" (PWild (PCon "DUse" (PVar "pub") (PVar "path") (PVar "loc"))) (ETuple (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EVar "path")) (EVar "loc")) (EVar "False")))
(DFunDef false "mapTyInDecl" (PWild (PCon "DEffect" (PVar "pub") (PVar "n") (PVar "dom") (PVar "axes") (PVar "o") (PVar "l"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "pub")) (EVar "n")) (EVar "dom")) (EVar "axes")) (EVar "o")) (EVar "l")) (EVar "False")))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DProp" (PVar "pub") (PVar "n") (PVar "params") (PVar "loc") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "params2") (PVar "c1")) (EApp (EApp (EVar "mapPropParamsB") (EVar "f")) (EVar "params"))) (DoLet false false (PTuple (PVar "body2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "body"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "n")) (EVar "params2")) (EVar "loc")) (EVar "body2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DTest" (PVar "pub") (PVar "n") (PVar "loc") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "b2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "body"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "n")) (EVar "loc")) (EVar "b2")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild) (rf "methods" None)) false))) (EBlock (DoLet false false (PTuple (PVar "ms2") (PVar "c")) (EApp (EApp (EVar "mapIfaceMethodsB") (EVar "f")) (EVar "methods"))) (DoExpr (ETuple (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EVar "ms2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DImpl" ((rf "tys" None) (rf "reqs" None) (rf "methods" None)) false))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c1")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoLet false false (PTuple (PVar "reqs2") (PVar "c2")) (EApp (EApp (EVar "mapRequiresB") (EVar "f")) (EVar "reqs"))) (DoLet false false (PTuple (PVar "ms2") (PVar "c3")) (EApp (EApp (EVar "mapImplMethodsB") (EVar "f")) (EVar "methods"))) (DoExpr (ETuple (EVariantUpdate "DImpl" (EVar "d") ((fa "tys" (EVar "tys2")) (fa "reqs" (EVar "reqs2")) (fa "methods" (EVar "ms2")))) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DTypeAlias" ((rf "tyAliasRhs" None)) false))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "tyAliasRhs"))) (DoExpr (ETuple (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasRhs" (EVar "t2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PAs "d" (PRec "DNewtype" ((rf "newtypeFieldTy" None)) false))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "newtypeFieldTy"))) (DoExpr (ETuple (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeFieldTy" (EVar "t2")))) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EBlock (DoLet false false (PTuple (PVar "bs2") (PVar "c")) (EApp (EApp (EVar "mapLetBindsB") (EVar "f")) (EVar "binds"))) (DoExpr (ETuple (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EVar "bs2")) (EVar "c")))))
(DFunDef false "mapTyInDecl" ((PVar "f") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "d2") (PVar "c")) (EApp (EApp (EVar "mapTyInDecl") (EVar "f")) (EVar "d"))) (DoExpr (ETuple (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EVar "d2")) (EVar "c")))))
(DTypeSig false "mapVariantsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyTuple (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Bool")))))
(DFunDef false "mapVariantsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapVariantsB" ((PVar "f") (PCons (PVar "v") (PVar "vs"))) (EBlock (DoLet false false (PTuple (PVar "v2") (PVar "c1")) (EApp (EApp (EVar "mapVariantB") (EVar "f")) (EVar "v"))) (DoLet false false (PTuple (PVar "vs2") (PVar "c2")) (EApp (EApp (EVar "mapVariantsB") (EVar "f")) (EVar "vs"))) (DoExpr (ETuple (EBinOp "::" (EVar "v2") (EVar "vs2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapVariantB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Variant") (TyTuple (TyCon "Variant") (TyCon "Bool")))))
(DFunDef false "mapVariantB" ((PVar "f") (PCon "Variant" (PVar "n") (PCon "ConPos" (PVar "tys")))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoExpr (ETuple (EApp (EApp (EVar "Variant") (EVar "n")) (EApp (EVar "ConPos") (EVar "tys2"))) (EVar "c")))))
(DFunDef false "mapVariantB" ((PVar "f") (PCon "Variant" (PVar "n") (PCon "ConNamed" (PVar "fields") (PVar "omitted")))) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "c")) (EApp (EApp (EVar "mapFieldsB") (EVar "f")) (EVar "fields"))) (DoExpr (ETuple (EApp (EApp (EVar "Variant") (EVar "n")) (EApp (EApp (EVar "ConNamed") (EVar "fs2")) (EVar "omitted"))) (EVar "c")))))
(DTypeSig false "mapFieldsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyTuple (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Bool")))))
(DFunDef false "mapFieldsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapFieldsB" ((PVar "f") (PCons (PCon "Field" (PVar "n") (PVar "t")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapFieldsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "Field") (EVar "n")) (EVar "t2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapPropParamsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyTuple (TyApp (TyCon "List") (TyCon "PropParam")) (TyCon "Bool")))))
(DFunDef false "mapPropParamsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapPropParamsB" ((PVar "f") (PCons (PCon "PropParam" (PVar "n") (PVar "l") (PVar "b") (PVar "t")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapPropParamsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PropParam") (EVar "n")) (EVar "l")) (EVar "b")) (EVar "t2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapIfaceMethodsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyTuple (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Bool")))))
(DFunDef false "mapIfaceMethodsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapIfaceMethodsB" ((PVar "f") (PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PTuple (PVar "m2") (PVar "c1")) (EApp (EApp (EVar "mapIfaceMethodB") (EVar "f")) (EVar "m"))) (DoLet false false (PTuple (PVar "ms2") (PVar "c2")) (EApp (EApp (EVar "mapIfaceMethodsB") (EVar "f")) (EVar "ms"))) (DoExpr (ETuple (EBinOp "::" (EVar "m2") (EVar "ms2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapIfaceMethodB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "IfaceMethod") (TyCon "Bool")))))
(DFunDef false "mapIfaceMethodB" ((PVar "f") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "mloc"))) (EBlock (DoLet false false (PTuple (PVar "ty2") (PVar "c")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "ty"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty2")) (EVar "None")) (EVar "mloc")) (EVar "c")))))
(DFunDef false "mapIfaceMethodB" ((PVar "f") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "cs"))) (PVar "mloc"))) (EBlock (DoLet false false (PTuple (PVar "ty2") (PVar "c1")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "ty"))) (DoLet false false (PTuple (PVar "cs2") (PVar "c2")) (EApp (EApp (EVar "mapFunClausesB") (EVar "f")) (EVar "cs"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty2")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EVar "cs2")))) (EVar "mloc")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapRequiresB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyTuple (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Bool")))))
(DFunDef false "mapRequiresB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapRequiresB" ((PVar "f") (PCons (PAs "r" (PRec "Require" ((rf "requireArgs" (PVar "tys"))) false)) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tys2") (PVar "c1")) (EApp (EApp (EVar "mapTyListB") (EVar "f")) (EVar "tys"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapRequiresB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVariantUpdate "Require" (EVar "r") ((fa "requireArgs" (EVar "tys2")))) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapImplMethodsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyTuple (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "Bool")))))
(DFunDef false "mapImplMethodsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapImplMethodsB" ((PVar "f") (PCons (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapImplMethodsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "ps")) (EVar "e2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapLetBindsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyTuple (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Bool")))))
(DFunDef false "mapLetBindsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapLetBindsB" ((PVar "f") (PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "cs2") (PVar "c1")) (EApp (EApp (EVar "mapFunClausesB") (EVar "f")) (EVar "clauses"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapLetBindsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EVar "cs2")) (EVar "site")) (EVar "bid")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapFunClause" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "mapFunClause" ((PVar "g") (PCon "FunClause" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "FunClause") (EVar "ps")) (EApp (EVar "g") (EVar "b"))))
(DTypeSig false "mapFunClausesB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool")))))
(DFunDef false "mapFunClausesB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapFunClausesB" ((PVar "f") (PCons (PCon "FunClause" (PVar "ps") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapFunClausesB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "e2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapTyInExpr" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "mapTyInExpr" (PWild (PCon "ELit" (PVar "l"))) (ETuple (EApp (EVar "ELit") (EVar "l")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EVar" (PVar "n"))) (ETuple (EApp (EVar "EVar") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "EApp") (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELam" (PVar "ps") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "c1")) (EApp (EApp (EVar "mapTyInPats") (EVar "f")) (EVar "ps"))) (DoLet false false (PTuple (PVar "b2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "ELam") (EVar "ps2")) (EVar "b2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "e1b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e1"))) (DoLet false false (PTuple (PVar "e2b") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e1b")) (EVar "e2b")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "arms2") (PVar "c2")) (EApp (EApp (EVar "mapArmsB") (EVar "f")) (EVar "arms"))) (DoExpr (ETuple (EApp (EApp (EVar "EMatch") (EVar "e0b")) (EVar "arms2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EBlock (DoLet false false (PTuple (PVar "cb") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "c"))) (DoLet false false (PTuple (PVar "tb") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "t"))) (DoLet false false (PTuple (PVar "elb") (PVar "c3")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "el"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EIf") (EVar "cb")) (EVar "tb")) (EVar "elb")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "a2")) (EVar "b2")) (EVar "r")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EUnOp" (PVar "op") (PVar "a") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EVar "a2")) (EVar "r")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "ca")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "cb")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EVar "a2")) (EVar "b2")) (EBinOp "||" (EVar "ca") (EVar "cb"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EFieldAccess" (PVar "e0") (PVar "n") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "EFieldAccess") (EVar "e0b")) (EVar "n")) (EVar "r")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ETuple" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "ETuple") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EListLit" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "EListLit") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EArrayLit" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "EArrayLit") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PTuple (PVar "lo2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "hi"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERangeList") (EVar "lo2")) (EVar "hi2")) (EVar "incl")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PTuple (PVar "lo2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "hi"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERangeArray") (EVar "lo2")) (EVar "hi2")) (EVar "incl")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "lo2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi2") (PVar "c3")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "hi"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "ESlice") (EVar "e0b")) (EVar "lo2")) (EVar "hi2")) (EVar "incl")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELetGroup" (PVar "binds") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "bs2") (PVar "c1")) (EApp (EApp (EVar "mapLetBindsB") (EVar "f")) (EVar "binds"))) (DoLet false false (PTuple (PVar "e2b") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e2"))) (DoExpr (ETuple (EApp (EApp (EVar "ELetGroup") (EVar "bs2")) (EVar "e2b")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" (PWild (PCon "ESection" (PCon "SecBare" (PVar "op") (PVar "at")))) (ETuple (EApp (EVar "ESection") (EApp (EApp (EVar "SecBare") (EVar "op")) (EVar "at"))) (EVar "False")))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e0") (PVar "at")))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EVar "e0b")) (EVar "at"))) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESection" (PCon "SecLeft" (PVar "e0") (PVar "op") (PVar "at")))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EVar "ESection") (EApp (EApp (EApp (EVar "SecLeft") (EVar "e0b")) (EVar "op")) (EVar "at"))) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "i2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "i"))) (DoExpr (ETuple (EApp (EApp (EVar "EIndex") (EVar "e0b")) (EVar "i2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "EAnnot") (EVar "e0b")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "EHeadAnnot") (EVar "e0b")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EBlock" (PVar "stmts"))) (EBlock (DoLet false false (PTuple (PVar "ss2") (PVar "c")) (EApp (EApp (EVar "mapDoStmtsB") (EVar "f")) (EVar "stmts"))) (DoExpr (ETuple (EApp (EVar "EBlock") (EVar "ss2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EBlock (DoLet false false (PTuple (PVar "ss2") (PVar "c")) (EApp (EApp (EVar "mapDoStmtsB") (EVar "f")) (EVar "stmts"))) (DoExpr (ETuple (EApp (EApp (EVar "EDo") (EVar "d")) (EVar "ss2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EStringInterp" (PVar "parts"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "c")) (EApp (EApp (EVar "mapInterpsB") (EVar "f")) (EVar "parts"))) (DoExpr (ETuple (EApp (EVar "EStringInterp") (EVar "ps2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EGuards" (PVar "arms"))) (EBlock (DoLet false false (PTuple (PVar "as2") (PVar "c")) (EApp (EApp (EVar "mapGuardArmsB") (EVar "f")) (EVar "arms"))) (DoExpr (ETuple (EApp (EVar "EGuards") (EVar "as2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERecordCreate" (PVar "n") (PVar "org") (PVar "fs"))) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "c")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "fs"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "n")) (EVar "org")) (EVar "fs2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "fs2") (PVar "c2")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "fs"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "ERecordUpdate") (EVar "e0b")) (EVar "fs2")) (EVar "r")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EVariantUpdate" (PVar "cn") (PVar "org") (PVar "e0") (PVar "fs"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoLet false false (PTuple (PVar "fs2") (PVar "c2")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "fs"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "cn")) (EVar "org")) (EVar "e0b")) (EVar "fs2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EBlock (DoLet false false (PTuple (PVar "kvs2") (PVar "c")) (EApp (EApp (EVar "mapKvsB") (EVar "f")) (EVar "kvs"))) (DoExpr (ETuple (EApp (EApp (EVar "EMapLit") (EVar "n")) (EVar "kvs2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EApp (EVar "ESetLit") (EVar "n")) (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EAsPat" (PVar "n") (PVar "e0"))) (EBlock (DoLet false false (PTuple (PVar "e0b") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e0"))) (DoExpr (ETuple (EApp (EApp (EVar "EAsPat") (EVar "n")) (EVar "e0b")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EOrPat" (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "es2") (PVar "c")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EApp (EVar "EOrPat") (EVar "es2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" (PWild (PCon "EMethodRef" (PVar "n"))) (ETuple (EApp (EVar "EMethodRef") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EDictApp" (PVar "n"))) (ETuple (EApp (EVar "EDictApp") (EVar "n")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EVarAt" (PVar "n") (PVar "a"))) (ETuple (EApp (EApp (EVar "EVarAt") (EVar "n")) (EVar "a")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "ERef" (PVar "n") (PVar "r"))) (ETuple (EApp (EApp (EVar "ERef") (EVar "n")) (EVar "r")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EMethodAt" (PVar "n") (PVar "r") (PVar "ev"))) (ETuple (EApp (EApp (EApp (EVar "EMethodAt") (EVar "n")) (EVar "r")) (EVar "ev")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EDictAt" (PVar "n") (PVar "r") (PVar "ev"))) (ETuple (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")) (EVar "False")))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "ELoc" (PVar "l") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" ((PVar "f") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e2")) (EVar "c")))))
(DFunDef false "mapTyInExpr" (PWild (PCon "ENumLit" (PVar "n") (PVar "ev") (PVar "lx"))) (ETuple (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EVar "ev")) (EVar "lx")) (EVar "False")))
(DFunDef false "mapTyInExpr" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (ETuple (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EVar "ev")) (EVar "lx")) (EVar "False")))
(DTypeSig false "mapTyInPat" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Pat") (TyTuple (TyCon "Pat") (TyCon "Bool")))))
(DFunDef false "mapTyInPat" ((PVar "f") (PVar "p")) (EIf (EApp (EVar "patHasAnnot") (EVar "p")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p")) (ETuple (EVar "p") (EVar "False"))))
(DTypeSig false "mapTyInPats" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))
(DFunDef false "mapTyInPats" ((PVar "f") (PVar "ps")) (EIf (EApp (EApp (EDictApp "any") (EVar "patHasAnnot")) (EVar "ps")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps")) (ETuple (EVar "ps") (EVar "False"))))
(DTypeSig false "mapAnnotsInPat" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "Pat") (TyTuple (TyCon "Pat") (TyCon "Bool")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PAnn" (PVar "p") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapTyFull") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "PAnn") (EVar "p2")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "h2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "h"))) (DoLet false false (PTuple (PVar "t2") (PVar "c2")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "PCons") (EVar "h2")) (EVar "t2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PTuple" (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EVar "PTuple") (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PList" (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EVar "PList") (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EVar "p2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "POr" (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "ps2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EApp (EVar "POr") (EVar "ps2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PRec" (PVar "n") (PVar "org") (PVar "fields") (PVar "open"))) (EBlock (DoLet false false (PTuple (PVar "fs2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInFields") (EVar "f")) (EVar "fields"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EVar "fs2")) (EVar "open")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" ((PVar "f") (PCon "PLoc" (PVar "l") (PVar "p"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "ch")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoExpr (ETuple (EApp (EApp (EVar "PLoc") (EVar "l")) (EVar "p2")) (EVar "ch")))))
(DFunDef false "mapAnnotsInPat" (PWild (PVar "p")) (ETuple (EVar "p") (EVar "False")))
(DTypeSig false "mapAnnotsInPats" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))
(DFunDef false "mapAnnotsInPats" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapAnnotsInPats" ((PVar "f") (PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "ps2") (PVar "c2")) (EApp (EApp (EVar "mapAnnotsInPats") (EVar "f")) (EVar "ps"))) (DoExpr (ETuple (EBinOp "::" (EVar "p2") (EVar "ps2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapAnnotsInFields" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyTuple (TyApp (TyCon "List") (TyCon "RecPatField")) (TyCon "Bool")))))
(DFunDef false "mapAnnotsInFields" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapAnnotsInFields" ((PVar "f") (PCons (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "Some" (PVar "p"))) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapAnnotsInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapAnnotsInFields") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EVar "p2"))) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapAnnotsInFields" ((PVar "f") (PCons (PVar "field") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "c")) (EApp (EApp (EVar "mapAnnotsInFields") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "field") (EVar "rest2")) (EVar "c")))))
(DTypeSig false "mapExprsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "mapExprsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapExprsB" ((PVar "f") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "es2") (PVar "c2")) (EApp (EApp (EVar "mapExprsB") (EVar "f")) (EVar "es"))) (DoExpr (ETuple (EBinOp "::" (EVar "e2") (EVar "es2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapArmsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyTuple (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Bool")))))
(DFunDef false "mapArmsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapArmsB" ((PVar "f") (PCons (PCon "Arm" (PVar "p") (PVar "gs") (PVar "b")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c0")) (EApp (EApp (EVar "mapTyInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "gs2") (PVar "c1")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "gs"))) (DoLet false false (PTuple (PVar "b2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c3")) (EApp (EApp (EVar "mapArmsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "Arm") (EVar "p2")) (EVar "gs2")) (EVar "b2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "c0") (EVar "c1")) (EVar "c2")) (EVar "c3"))))))
(DTypeSig false "mapGuardsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool")))))
(DFunDef false "mapGuardsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapGuardsB" ((PVar "f") (PCons (PCon "GBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "g2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "g"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "GBool") (EVar "g2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapGuardsB" ((PVar "f") (PCons (PCon "GBind" (PVar "p") (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c0")) (EApp (EApp (EVar "mapTyInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "g2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "g"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p2")) (EVar "g2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EVar "c0") (EVar "c1")) (EVar "c2"))))))
(DTypeSig false "mapGuardArmsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyTuple (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Bool")))))
(DFunDef false "mapGuardArmsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapGuardArmsB" ((PVar "f") (PCons (PCon "GuardArm" (PVar "gs") (PVar "b")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "gs2") (PVar "c1")) (EApp (EApp (EVar "mapGuardsB") (EVar "f")) (EVar "gs"))) (DoLet false false (PTuple (PVar "b2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "b"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c3")) (EApp (EApp (EVar "mapGuardArmsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GuardArm") (EVar "gs2")) (EVar "b2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DTypeSig false "mapDoStmtsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyTuple (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Bool")))))
(DFunDef false "mapDoStmtsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapDoStmtsB" ((PVar "f") (PCons (PVar "s") (PVar "ss"))) (EBlock (DoLet false false (PTuple (PVar "s2") (PVar "c1")) (EApp (EApp (EVar "mapDoStmtB") (EVar "f")) (EVar "s"))) (DoLet false false (PTuple (PVar "ss2") (PVar "c2")) (EApp (EApp (EVar "mapDoStmtsB") (EVar "f")) (EVar "ss"))) (DoExpr (ETuple (EBinOp "::" (EVar "s2") (EVar "ss2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapDoStmtB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyCon "DoStmt") (TyTuple (TyCon "DoStmt") (TyCon "Bool")))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoExpr" (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EVar "DoExpr") (EVar "e2")) (EVar "c")))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoBind" (PVar "p") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "c1")) (EApp (EApp (EVar "mapTyInPat") (EVar "f")) (EVar "p"))) (DoLet false false (PTuple (PVar "e2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "DoBind") (EVar "p2")) (EVar "e2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e2")) (EVar "site")) (EVar "c")))))
(DFunDef false "mapDoStmtB" ((PVar "f") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoExpr (ETuple (EApp (EApp (EVar "DoAssign") (EVar "x")) (EVar "e2")) (EVar "c")))))
(DTypeSig false "mapInterpsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyTuple (TyApp (TyCon "List") (TyCon "InterpPart")) (TyCon "Bool")))))
(DFunDef false "mapInterpsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapInterpsB" ((PVar "f") (PCons (PCon "InterpStr" (PVar "s")) (PVar "rest0"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "c")) (EApp (EApp (EVar "mapInterpsB") (EVar "f")) (EVar "rest0"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "InterpStr") (EVar "s")) (EVar "rest2")) (EVar "c")))))
(DFunDef false "mapInterpsB" ((PVar "f") (PCons (PCon "InterpExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "e2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapInterpsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "InterpExpr") (EVar "e2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig false "mapFieldAssignsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyTuple (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Bool")))))
(DFunDef false "mapFieldAssignsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapFieldAssignsB" ((PVar "f") (PCons (PCon "FieldAssign" (PVar "n") (PVar "v")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "v"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c2")) (EApp (EApp (EVar "mapFieldAssignsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EVar "v2")) (EVar "rest2")) (EBinOp "||" (EVar "c1") (EVar "c2"))))))
(DTypeSig true "mapFieldAssign" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign"))))
(DFunDef false "mapFieldAssign" ((PVar "g") (PCon "FieldAssign" (PVar "n") (PVar "v"))) (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EApp (EVar "g") (EVar "v"))))
(DTypeSig false "mapKvsB" (TyFun (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Expr"))) (TyCon "Bool")))))
(DFunDef false "mapKvsB" (PWild (PList)) (ETuple (EListLit) (EVar "False")))
(DFunDef false "mapKvsB" ((PVar "f") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "k2") (PVar "c1")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "k"))) (DoLet false false (PTuple (PVar "v2") (PVar "c2")) (EApp (EApp (EVar "mapTyInExpr") (EVar "f")) (EVar "v"))) (DoLet false false (PTuple (PVar "rest2") (PVar "c3")) (EApp (EApp (EVar "mapKvsB") (EVar "f")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest2")) (EBinOp "||" (EBinOp "||" (EVar "c1") (EVar "c2")) (EVar "c3"))))))
(DData Public "SiblingPair" () ((variant "SiblingPair" (ConNamed (field "spSibling" (TyCon "String")) (field "spSubject" (TyCon "String"))))) ())
(DTypeSig true "arithDispatchMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "+"))) (EApp (EVar "Some") (ELit (LString "add"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "-"))) (EApp (EVar "Some") (ELit (LString "sub"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "*"))) (EApp (EVar "Some") (ELit (LString "mul"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "/"))) (EApp (EVar "Some") (ELit (LString "div"))))
(DFunDef false "arithDispatchMethod" ((PLit (LString "%"))) (EApp (EVar "Some") (ELit (LString "rem"))))
(DFunDef false "arithDispatchMethod" (PWild) (EVar "None"))
(DTypeSig true "binopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "binopMethod" ((PLit (LString "=="))) (EApp (EVar "Some") (ELit (LString "eq"))))
(DFunDef false "binopMethod" ((PLit (LString "/="))) (EApp (EVar "Some") (ELit (LString "eq"))))
(DFunDef false "binopMethod" ((PLit (LString "<"))) (EApp (EVar "Some") (ELit (LString "lt"))))
(DFunDef false "binopMethod" ((PLit (LString ">"))) (EApp (EVar "Some") (ELit (LString "gt"))))
(DFunDef false "binopMethod" ((PLit (LString "<="))) (EApp (EVar "Some") (ELit (LString "lte"))))
(DFunDef false "binopMethod" ((PLit (LString ">="))) (EApp (EVar "Some") (ELit (LString "gte"))))
(DFunDef false "binopMethod" ((PLit (LString "++"))) (EApp (EVar "Some") (ELit (LString "append"))))
(DFunDef false "binopMethod" (PWild) (EVar "None"))
(DTypeSig true "binopDispatchMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "binopDispatchMethod" ((PVar "op")) (EMatch (EApp (EVar "arithDispatchMethod") (EVar "op")) (arm (PCon "Some" (PVar "method")) () (EApp (EVar "Some") (EVar "method"))) (arm (PCon "None") () (EApp (EVar "binopMethod") (EVar "op")))))
(DTypeSig true "unopMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unopMethod" ((PLit (LString "-"))) (EApp (EVar "Some") (ELit (LString "negate"))))
(DFunDef false "unopMethod" (PWild) (EVar "None"))
