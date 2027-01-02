# META
source_lines=433
stages=DESUGAR,MARK
# SOURCE
-- Writing the module's text: fresh names and the scope they are counted in, lines
-- and `define` headers with their linkage, each registered with the symbol registry.

import backend.emit_support.{bindingOrigin}
import backend.llvm_emit_input.{EmitInput}
import backend.llvm_emit_state.{
  TrmcCtx(..), GDispCtx(..), ClauseReturn(..), Emit, bufRef, lamsRef,
  emitHalfWhole, packageMode, toldOrigin, unitMode
}
import backend.llvm_emit_types.{LTy}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmSymbol(..), Prototype(..), SymbolDefect,
  SymbolRegistry, declareSymbol, defineSymbol, prototypeText, unresolved,
  waitingNames
}
import backend.llvm_text_coverage.{CallModifier(..), currentDefine, enterDefine}
import backend.llvm_word_places.{placedParams}
import frontend.ast.{Loc}
import ir.extern_lower.{externRuntimeKey}
import list.{head}
import support.ordmap.{omInsert, omLookup}
import support.symbol_encoding.{encodeComponent}
import support.symbol_origin.{SymbolOrigin(..)}
import support.util.{reverseL}
import types.symbol_origins as SO

-- The function attributes after the parameter list of each define emitted for
-- top-level function [name], its raw worker included: ` noinline`
-- when `@noinline` marks it, so LLVM keeps it a symbol of its own however small
-- or singly called it is.
export
fnAttrs : Emit -> String -> String
fnAttrs e name = match omLookup name e.input.noInlineFns
  Some _ => " noinline"
  None => ""

-- Two counters number what the emitter mints.
--
-- `freshId` counts within a scope: an emitting module, an impl group, or `program`
-- (`setScope*`).  It numbers what must be unique in the whole module: constants and
-- lifted defines.  Such a name is `<family>[_<subject>].<scope>.<N>`, so an edit in
-- one module renames nothing in another (#2726).  No part but the separators holds a
-- `.` (`private_mangle.safeChar`), so the last two split it exactly.  A scope's
-- counter starts at `e.counter0` and is never reset.  Static data cells count apart
-- (`generatedName`), so a constant that becomes static renames nothing else.
--
-- `freshLocal` counts within a define.  It numbers registers and labels, which LLVM
-- scopes to the function, so a define's text depends on nothing emitted before it.
freshId : Emit -> Int
freshId e = nextOfCounter e (scopeWord e)

nextOfCounter : Emit -> String -> Int
nextOfCounter e k =
  let n = optionOr e.counter0 (omLookup k !e.counters)
  e.counters := omInsert k (n + 1) !e.counters
  n

-- The current scope as an LLVM-name-safe word.  `curModule` may hold an impl
-- group's key (`impl:List_eq`), and `:` is not in LLVM's unquoted-identifier set,
-- so the NAME form maps it to `_` while the marker keeps the readable spelling.
export
scopeWord : Emit -> String
scopeWord e = !e.curModule

export
generatedName : Emit -> LN.GeneratedFamily -> String -> String
generatedName e family subject =
  let ordinal = match family
    -- `|` is outside the alphabet of a scope word, so the key is no scope's.
    LN.GenDataCell => nextOfCounter e "\{scopeWord e}|data"
    _ => freshId e
  LN.llvmName (LN.LGeneratedName family (scopeWord e) subject ordinal)

export
scopeProgram : String
scopeProgram = "program"

-- The scope of the image's registration tables.  They list every module's
-- constant cells, so they change whenever any module gains or loses one; in a
-- scope of their own, nothing imports from the partition that changes.
export
scopeImage : String
scopeImage = "image"

export
setScope : Emit -> String -> Unit
setScope e s =
  e.curModule := s
  e.bindLinkage := ""

-- Run `act` attributed to `program` and restore the demanding scope afterwards.
-- The callers are the demand-emitted WHOLE-PROGRAM entities — method-table slot
-- wrappers, super-count globals, the none-discriminant cell — each emitted once,
-- from inside whichever module's
-- body first needs it.  Drawing their gensyms from that module's counter would
-- make one module's ids depend on another module's demand order, which is the
-- coupling #2726 exists to remove.
export
withProgramScope : Emit -> (Unit -> Unit) -> Unit
withProgramScope e act = withScope e scopeProgram act

export
withScope : Emit -> String -> (Unit -> Unit) -> Unit
withScope e scope act =
  let saved = !e.curModule
  let linkage = !e.bindLinkage
  setScope e scope
  act ()
  setScope e saved
  e.bindLinkage := linkage

-- Attribute what follows to the module that owns `bindName`.  A generated
-- function goes with the function it was made for: a copy's name is a digest of
-- the caller's own code, so in `program` every edit of that code would change the
-- one partition that all the others import from.
export
setScopeOfBind : Emit -> String -> Unit
setScopeOfBind e bind = match e.symbolOrigins
  None => setScope e scopeProgram
  Some origins => match omLookup bind origins.functions
    None => panic ("llvm: missing symbol origin for " ++ bind)
    Some origin =>
      match SO.ownerModule origins.functions bind
        Some mid => setScope e ("module." ++ encodeComponent mid)
        None => setScope e scopeProgram
      e.bindLinkage := unitLinkage e.input origin

-- The head a unit defines a function of [origin] with, `""` for the unit's
-- ordinary one.  A local the lift pass made top level is named from its
-- function alone, and an inlined copy of that function in another unit lifts
-- a local of the same name, so it stays internal.
export
unitLinkage : EmitInput -> SO.SymbolOrigin -> String
unitLinkage input origin =
  if unitMode input then match origin
    SO.GeneratedOrigin "lifted-local" _ => "define internal"
    _ => ""
  else
    ""

-- The marker line that precedes every TOP-LEVEL entity, naming the scope its
-- gensyms were drawn from.  `;` is LLVM's line comment, so it is inert IR and a
-- pure partitioning aid for the consumer (#2727/#2752).
--
-- Column 0 is load-bearing: a consumer keys on `^; mdk-module` to find entity
-- boundaries, so a marker inside a define's body would read as a boundary that is
-- not one (#2753 review S3-9).  There are none: this is called only from
-- `beginDefine` and `emitGlobal`, both of which write at top level.
markScope : Emit -> Unit
markScope e = emit e "; mdk-module \{!e.curModule}"

export
freshLocal : Emit -> Int
freshLocal e =
  let n = !e.defineCounter
  e.defineCounter := n + 1
  n

export
freshReg : Emit -> String
freshReg e = "%t" ++ intToString (freshLocal e)

-- What belongs to the define being emitted: the counter of `freshLocal`, the tables
-- keyed by its registers, and the tail contexts, whose labels and slots are its own.
--
data DefScope =
  DefScope Int (List String) (List (String, LTy)) (List (String, (String, Int))) TrmcCtx GDispCtx ClauseReturn CallModifier String

-- Start a fresh `define` scope, returning the enclosing one (for `endDefine`).
--
-- It also writes the define's `; mdk-module` marker, so every define has exactly one
-- and a lifted one carries its own.
export
beginDefine : Emit -> DefScope
beginDefine e =
  let saved =
    DefScope
      !e.defineCounter
      !e.entryLines
      !e.closureRetTy
      !e.directFn
      !e.trmcCtx
      !e.gDispCtx
      !e.clauseReturn
      !e.nativeCallModifier
      (currentDefine !e.coverage)
  markScope e
  e.defineCounter := 0
  e.entryLines := []
  e.closureRetTy := []
  e.directFn := []
  e.trmcCtx := TrmcOff
  e.gDispCtx := GDispOff
  e.clauseReturn := JoinValue
  e.nativeCallModifier := OrdinaryCall
  saved

-- restore the enclosing `define` scope (only needed where a define NESTS inside
-- another's emission, i.e. at each bufRef save/restore swap).
export
endDefine : Emit -> DefScope -> Unit
endDefine e (DefScope n al rt df trmc gd st modifier caller) =
  e.coverage := enterDefine caller !e.coverage
  e.defineCounter := n
  e.entryLines := al
  e.closureRetTy := rt
  e.directFn := df
  e.trmcCtx := trmc
  e.gDispCtx := gd
  e.clauseReturn := st
  e.nativeCallModifier := modifier

-- Write a define that nests inside another's emission: [act] writes its header and its
-- body, which go to the lifted defines, and the enclosing define continues after.
export
liftDefine : Emit -> (Unit -> Unit) -> Unit
liftDefine e act =
  let saved = !(bufRef e)
  bufRef e := []
  let scope = beginDefine e
  act ()
  closeDefine e
  emit e ""
  lamsRef e := !(bufRef e) ++ !(lamsRef e)
  endDefine e scope
  bufRef e := saved

export
emit : Emit -> String -> Unit
emit e line = let buf = e.buf in buf := line :: !buf

-- Apply one registry step: keep the registry it returns, or keep the defect it
-- found.
export
registerL : Emit ->
  (SymbolRegistry -> Result SymbolDefect SymbolRegistry) ->
  Unit
registerL e step = match step !e.symbols
  Ok reg => e.symbols := reg
  Err d => e.symbolDefects := d :: !e.symbolDefects

-- Where a define's text goes: the buffer at top level, or the side buffer a
-- lifted define is spliced into `lams` from.
public export data DefineSite = TopLevelDefine | LiftedDefine

-- The header line of a define of `@<sym>` with [proto], registered as it is
-- written.  Inside `emitAsDeclares` a top-level define is the other half's, so it
-- is registered as declared and kept for the `declare` it becomes.  A native
-- define takes its parameters as `placedParams` places them.
export
defineHeader : Emit -> DefineSite -> String -> Prototype -> Unit
defineHeader e site sym proto =
  defineHeaderAs e (defineHeadAt e site) site sym proto

export
defineHeaderAs : Emit -> String -> DefineSite -> String -> Prototype -> Unit
defineHeaderAs e head site sym given =
  let origin = !e.symOrigin
  let (proto, restored) = placedProto given
  e.entryLines := reverseL restored ++ !e.entryLines
  e.coverage := enterDefine sym !e.coverage
  match (site, !e.hiddenDefines)
    (TopLevelDefine, Some walked) =>
      registerL e (declareSymbol (Generated sym) proto origin)
      e.hiddenDefines := Some ((sym, proto) :: walked)
    _ =>
      registerL e (defineSymbol (Generated sym) proto origin)
      if head == "define internal" then
        e.internalDefines := omInsert sym proto !e.internalDefines
      else if toldOrigin e.input origin then
        e.exported := omInsert sym proto !e.exported
      else if unitMode e.input then
        e.keptSymbols := omInsert sym proto !e.keptSymbols
  emit e "\{head} \{prototypeText sym proto} {"

placedProto : Prototype -> (Prototype, List String)
placedProto (FuncProto TailCC ret ps attrs) =
  let (placed, restored) = placedParams ps
  (FuncProto TailCC ret placed attrs, restored)
placedProto proto = (proto, [])

-- the origin of what the module writes outside any binding (the preamble and
-- the user externs' declares)
export
moduleOrigin : SymbolOrigin
moduleOrigin = SymbolOrigin "module" "" 0 0

-- Attribute the symbols written next to the binding [name] at [loc].
export
setSymOrigin : Emit -> String -> Loc -> Unit
setSymOrigin e name loc = e.symOrigin := bindingOrigin name loc

-- Every defect this emission found, in the order found, then (when [closed]) one
-- for each symbol a call still waits for.
export
symbolDefectsL : Emit -> Bool -> List SymbolDefect
symbolDefectsL e closed =
  reverseL !e.symbolDefects ++ (if closed then unresolved !e.symbols else [])

-- A constant-size stack slot belongs in its define's entry block, where LLVM can
-- promote it to a register; one emitted mid-function, past a branch, is a dynamic
-- alloca that blocks promotion and inlining.  The line is held per define and
-- [closeDefine] splices it in after `entry:`, behind the lines that restore the
-- define's parameters.
export
emitEntryAlloca : Emit -> String -> Unit
emitEntryAlloca e line = e.entryLines := line :: !e.entryLines

-- Close the current define: its held entry lines (newest first) go right after
-- the nearest `entry:` in the buffer, in emission order, then the closing brace.
-- The buffer is newest-first, so the held lines splice in as they are.
export
closeDefine : Emit -> Unit
closeDefine e =
  e.buf := spliceAfterEntry !e.entryLines !e.buf
  e.entryLines := []
  emit e "}"

spliceAfterEntry : List String -> List String -> List String
spliceAfterEntry [] buf = buf
spliceAfterEntry newestFirst buf = spliceGo newestFirst buf []

spliceGo : List String -> List String -> List String -> List String
spliceGo _ [] _ = panic "internal error: define has no entry label"
spliceGo newestFirst (l :: rest) acc =
  if l == "entry:" then
    reverseL acc ++ newestFirst ++ (l :: rest)
  else
    spliceGo newestFirst rest (l :: acc)

-- Declare each symbol the unit's text names and another unit defines.  A name
-- no unit exports stays waiting, and the registry reports it.
export
declareForeign : Emit -> Unit
declareForeign e = match e.input.unitInput
  None => ()
  Some unit =>
    setScope e scopeProgram
    markScope e
    each
      (name => match omLookup name unit.unitForeign.ufSymbols
        None => ()
        Some proto =>
          e.declaredForeign := name :: !e.declaredForeign
          registerL e (declareSymbol (Generated name) proto moduleOrigin)
          emit e (match proto
            DataProto ty => "@\{name} = external global \{ty}"
            FuncProto _ _ _ _ => "declare \{prototypeText name proto}"))
      (waitingNames !e.symbols)

-- [kind] (`global`, `constant`) with the linkage a package's definitions take.
export
packageLinkage : Emit -> String -> String
packageLinkage e kind = if packageMode e.input then "internal \{kind}" else kind

-- [kind] with the linkage of a definition other units read: a top-level value's
-- cell, a site table.  In a unit it is `weak`.  lld copies a definition into each
-- module that reads it, unless another may stand in for it at link time, and it
-- compiles a module again whenever one it copied from changes.  A `weak` cell is
-- read where it is defined, so an edit to its unit compiles that unit alone
-- (test/build_native_medaka.sh, "CROSS-PARTITION IMPORTING").
export
sharedLinkage : Emit -> String -> String
sharedLinkage e kind =
  if unitMode e.input then "weak \{kind}" else packageLinkage e kind

-- The head of every function `define` except `@mdk_program_main`, the one symbol
-- the C runtime calls.  A whole-mode module is the only Medaka code in its link,
-- so its functions are `internal`, and clang drops the ones nothing reaches before
-- optimising them.  On a small program that is most of the prelude's impls, and
-- most of its compile time.  The two halves of a prelude-object build call each
-- other's symbols, so their defines keep external linkage.  A text partitioner
-- that splits a whole-mode module (`test/lib/pcg_partition.sh`) must promote
-- these to hidden visibility, as it does `internal` globals.
defineHead : Emit -> String
defineHead e =
  if e.input.emitHalf == emitHalfWhole && not (unitMode e.input) then
    "define internal"
  else
    "define"

-- The head of a define at [site].  A unit's lifted defines are its own, so
-- they stay internal; its top-level ones are what other units call.
defineHeadAt : Emit -> DefineSite -> String
defineHeadAt e LiftedDefine =
  if unitMode e.input then "define internal" else defineHead e
defineHeadAt e TopLevelDefine = match !e.bindLinkage
  "" => defineHead e
  head => head

-- Run `act` (an ordinary emitFn/emitGroup), then throw its BODY TEXT away and keep
-- only a `declare` per define it produced.
--
-- Running it and discarding the output is the whole point, not waste: emitting a
-- prelude body is what REGISTERS the slot wrappers that `prelude.o`
-- only declares, so the program half defines exactly the set the prelude half
-- demanded.  The lifted lambdas/strings/
-- dict-cells it also produces land (dead) in `e.lams` and are dropped by
-- `--gc-sections` — they cost IR lines, not correctness, and their names cannot
-- collide with prelude.o's (disjoint gensym range, see programHalfIdBase).
--
-- Each `declare` is rendered from the prototype the walk's own `defineHeader`
-- registered, never re-derived, which is what makes the two halves' ABI
-- impossible to drift apart.  It also handles, for free, the cases where a bind
-- emits no define (a TMC dispatch-group MEMBER) or more than one (a raw
-- worker): whatever was written at top level is exactly what gets declared.  A
-- lifted define the walk writes stays a definition in `lams`.
export
emitAsDeclares : Emit -> (Unit -> Unit) -> Unit
emitAsDeclares e act =
  let saved = (bufRef e).value
  let outer = !e.hiddenDefines
  bufRef e := []
  e.hiddenDefines := Some []
  act ()
  let walked = optionOr [] !e.hiddenDefines
  e.hiddenDefines := outer
  bufRef e := saved
  each
    ((sym, proto) => emit e ("declare " ++ prototypeText sym proto))
    (reverseL walked)

-- emit each constant preamble line in order; the strings live in
-- backend.llvm_preamble (pure data) so this module's `emit`/`Emit` machinery
-- stays here without a circular import.
export
emitLines : Emit -> List String -> Unit
emitLines e lines = each (emit e) lines

export
runtimeName : Emit -> String -> String
runtimeName e symbol = optionOr "" (externRuntimeKey e.externFacts symbol)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindingOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "ClauseReturn" true) (mem "Emit" false) (mem "bufRef" false) (mem "lamsRef" false) (mem "emitHalfWhole" false) (mem "packageMode" false) (mem "toldOrigin" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "declareSymbol" false) (mem "defineSymbol" false) (mem "prototypeText" false) (mem "unresolved" false) (mem "waitingNames" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true) (mem "currentDefine" false) (mem "enterDefine" false))))
(DUse false (UseGroup ("backend" "llvm_word_places") ((mem "placedParams" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseAlias ("types" "symbol_origins") "SO"))
(DTypeSig true "fnAttrs" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fnAttrs" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "e") "input") "noInlineFns")) (arm (PCon "Some" PWild) () (ELit (LString " noinline"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "freshId" (TyFun (TyCon "Emit") (TyCon "Int")))
(DFunDef false "freshId" ((PVar "e")) (EApp (EApp (EVar "nextOfCounter") (EVar "e")) (EApp (EVar "scopeWord") (EVar "e"))))
(DTypeSig false "nextOfCounter" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "nextOfCounter" ((PVar "e") (PVar "k")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "e") "counter0")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "e") "counters"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "counters")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EUnOp "!" (EFieldAccess (EVar "e") "counters"))))) (DoExpr (EVar "n"))))
(DTypeSig true "scopeWord" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "scopeWord" ((PVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "curModule")))
(DTypeSig true "generatedName" (TyFun (TyCon "Emit") (TyFun (TyCon "LN.GeneratedFamily") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "generatedName" ((PVar "e") (PVar "family") (PVar "subject")) (EBlock (DoLet false false (PVar "ordinal") (EMatch (EVar "family") (arm (PCon "LN.GenDataCell") () (EApp (EApp (EVar "nextOfCounter") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "scopeWord") (EVar "e")))) (ELit (LString "|data"))))) (arm PWild () (EApp (EVar "freshId") (EVar "e"))))) (DoExpr (EApp (EVar "LN.llvmName") (EApp (EApp (EApp (EApp (EVar "LN.LGeneratedName") (EVar "family")) (EApp (EVar "scopeWord") (EVar "e"))) (EVar "subject")) (EVar "ordinal"))))))
(DTypeSig true "scopeProgram" (TyCon "String"))
(DFunDef false "scopeProgram" () (ELit (LString "program")))
(DTypeSig true "scopeImage" (TyCon "String"))
(DFunDef false "scopeImage" () (ELit (LString "image")))
(DTypeSig true "setScope" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "setScope" ((PVar "e") (PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curModule")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "bindLinkage")) (ELit (LString ""))))))
(DTypeSig true "withProgramScope" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "withProgramScope" ((PVar "e") (PVar "act")) (EApp (EApp (EApp (EVar "withScope") (EVar "e")) (EVar "scopeProgram")) (EVar "act")))
(DTypeSig true "withScope" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "withScope" ((PVar "e") (PVar "scope") (PVar "act")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "curModule"))) (DoLet false false (PVar "linkage") (EUnOp "!" (EFieldAccess (EVar "e") "bindLinkage"))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scope"))) (DoExpr (EApp (EVar "act") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "bindLinkage")) (EVar "linkage")))))
(DTypeSig true "setScopeOfBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "setScopeOfBind" ((PVar "e") (PVar "bind")) (EMatch (EFieldAccess (EVar "e") "symbolOrigins") (arm (PCon "None") () (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (arm (PCon "Some" (PVar "origins")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "bind")) (EFieldAccess (EVar "origins") "functions")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: missing symbol origin for ")) (EVar "bind")))) (arm (PCon "Some" (PVar "origin")) () (EBlock (DoExpr (EMatch (EApp (EApp (EVar "SO.ownerModule") (EFieldAccess (EVar "origins") "functions")) (EVar "bind")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EVar "setScope") (EVar "e")) (EBinOp "++" (ELit (LString "module.")) (EApp (EVar "encodeComponent") (EVar "mid"))))) (arm (PCon "None") () (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "bindLinkage")) (EApp (EApp (EVar "unitLinkage") (EFieldAccess (EVar "e") "input")) (EVar "origin"))))))))))
(DTypeSig true "unitLinkage" (TyFun (TyCon "EmitInput") (TyFun (TyCon "SO.SymbolOrigin") (TyCon "String"))))
(DFunDef false "unitLinkage" ((PVar "input") (PVar "origin")) (EIf (EApp (EVar "unitMode") (EVar "input")) (EMatch (EVar "origin") (arm (PCon "SO.GeneratedOrigin" (PLit (LString "lifted-local")) PWild) () (ELit (LString "define internal"))) (arm PWild () (ELit (LString "")))) (ELit (LString ""))))
(DTypeSig false "markScope" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "markScope" ((PVar "e")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-module ")) (EApp (EVar "$core.display") (EUnOp "!" (EFieldAccess (EVar "e") "curModule")))) (ELit (LString "")))))
(DTypeSig true "freshLocal" (TyFun (TyCon "Emit") (TyCon "Int")))
(DFunDef false "freshLocal" ((PVar "e")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "e") "defineCounter"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defineCounter")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig true "freshReg" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "freshReg" ((PVar "e")) (EBinOp "++" (ELit (LString "%t")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))))
(DData Private "DefScope" () ((variant "DefScope" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int")))) (TyCon "TrmcCtx") (TyCon "GDispCtx") (TyCon "ClauseReturn") (TyCon "CallModifier") (TyCon "String")))) ())
(DTypeSig true "beginDefine" (TyFun (TyCon "Emit") (TyCon "DefScope")))
(DFunDef false "beginDefine" ((PVar "e")) (EBlock (DoLet false false (PVar "saved") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefScope") (EUnOp "!" (EFieldAccess (EVar "e") "defineCounter"))) (EUnOp "!" (EFieldAccess (EVar "e") "entryLines"))) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy"))) (EUnOp "!" (EFieldAccess (EVar "e") "directFn"))) (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx"))) (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx"))) (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (EUnOp "!" (EFieldAccess (EVar "e") "nativeCallModifier"))) (EApp (EVar "currentDefine") (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))))) (DoExpr (EApp (EVar "markScope") (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defineCounter")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "directFn")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "TrmcOff"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "GDispOff"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "JoinValue"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "OrdinaryCall"))) (DoExpr (EVar "saved"))))
(DTypeSig true "endDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "DefScope") (TyCon "Unit"))))
(DFunDef false "endDefine" ((PVar "e") (PCon "DefScope" (PVar "n") (PVar "al") (PVar "rt") (PVar "df") (PVar "trmc") (PVar "gd") (PVar "st") (PVar "modifier") (PVar "caller"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "coverage")) (EApp (EApp (EVar "enterDefine") (EVar "caller")) (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defineCounter")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EVar "al"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EVar "rt"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "directFn")) (EVar "df"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "trmc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "gd"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "st"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "modifier")))))
(DTypeSig true "liftDefine" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "liftDefine" ((PVar "e") (PVar "act")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EApp (EVar "bufRef") (EVar "e")))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EListLit))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EVar "act") (ELit LUnit))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "lamsRef") (EVar "e"))) (EBinOp "++" (EUnOp "!" (EApp (EVar "bufRef") (EVar "e"))) (EUnOp "!" (EApp (EVar "lamsRef") (EVar "e")))))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EVar "saved")))))
(DTypeSig true "emit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emit" ((PVar "e") (PVar "line")) (ELet false (PVar "buf") (EFieldAccess (EVar "e") "buf") (EApp (EApp (EVar "$setRef") (EVar "buf")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "buf"))))))
(DTypeSig true "registerL" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))) (TyCon "Unit"))))
(DFunDef false "registerL" ((PVar "e") (PVar "step")) (EMatch (EApp (EVar "step") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (arm (PCon "Ok" (PVar "reg")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symbols")) (EVar "reg"))) (arm (PCon "Err" (PVar "d")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symbolDefects")) (EBinOp "::" (EVar "d") (EUnOp "!" (EFieldAccess (EVar "e") "symbolDefects")))))))
(DData Public "DefineSite" () ((variant "TopLevelDefine" (ConPos)) (variant "LiftedDefine" (ConPos))) ())
(DTypeSig true "defineHeader" (TyFun (TyCon "Emit") (TyFun (TyCon "DefineSite") (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyCon "Unit"))))))
(DFunDef false "defineHeader" ((PVar "e") (PVar "site") (PVar "sym") (PVar "proto")) (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (EApp (EApp (EVar "defineHeadAt") (EVar "e")) (EVar "site"))) (EVar "site")) (EVar "sym")) (EVar "proto")))
(DTypeSig true "defineHeaderAs" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "DefineSite") (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyCon "Unit")))))))
(DFunDef false "defineHeaderAs" ((PVar "e") (PVar "head") (PVar "site") (PVar "sym") (PVar "given")) (EBlock (DoLet false false (PVar "origin") (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))) (DoLet false false (PTuple (PVar "proto") (PVar "restored")) (EApp (EVar "placedProto") (EVar "given"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "restored")) (EUnOp "!" (EFieldAccess (EVar "e") "entryLines"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "coverage")) (EApp (EApp (EVar "enterDefine") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))))) (DoExpr (EMatch (ETuple (EVar "site") (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines"))) (arm (PTuple (PCon "TopLevelDefine") (PCon "Some" (PVar "walked"))) () (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EVar "proto")) (EVar "origin")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "hiddenDefines")) (EApp (EVar "Some") (EBinOp "::" (ETuple (EVar "sym") (EVar "proto")) (EVar "walked"))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EVar "proto")) (EVar "origin")))) (DoExpr (EIf (EBinOp "==" (EVar "head") (ELit (LString "define internal"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "internalDefines")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "internalDefines")))) (EIf (EApp (EApp (EVar "toldOrigin") (EFieldAccess (EVar "e") "input")) (EVar "origin")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "exported")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "exported")))) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "keptSymbols")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "keptSymbols")))) (ELit LUnit))))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "sym")) (EVar "proto")))) (ELit (LString " {")))))))
(DTypeSig false "placedProto" (TyFun (TyCon "Prototype") (TyTuple (TyCon "Prototype") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedProto" ((PCon "FuncProto" (PCon "TailCC") (PVar "ret") (PVar "ps") (PVar "attrs"))) (EBlock (DoLet false false (PTuple (PVar "placed") (PVar "restored")) (EApp (EVar "placedParams") (EVar "ps"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (EVar "ret")) (EVar "placed")) (EVar "attrs")) (EVar "restored")))))
(DFunDef false "placedProto" ((PVar "proto")) (ETuple (EVar "proto") (EListLit)))
(DTypeSig true "moduleOrigin" (TyCon "SymbolOrigin"))
(DFunDef false "moduleOrigin" () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "setSymOrigin" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "setSymOrigin" ((PVar "e") (PVar "name") (PVar "loc")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "loc"))))
(DTypeSig true "symbolDefectsL" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "symbolDefectsL" ((PVar "e") (PVar "closed")) (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "symbolDefects"))) (EIf (EVar "closed") (EApp (EVar "unresolved") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EListLit))))
(DTypeSig true "emitEntryAlloca" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitEntryAlloca" ((PVar "e") (PVar "line")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EBinOp "::" (EVar "line") (EUnOp "!" (EFieldAccess (EVar "e") "entryLines")))))
(DTypeSig true "closeDefine" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "closeDefine" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "buf")) (EApp (EApp (EVar "spliceAfterEntry") (EUnOp "!" (EFieldAccess (EVar "e") "entryLines"))) (EUnOp "!" (EFieldAccess (EVar "e") "buf"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EListLit))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "}"))))))
(DTypeSig false "spliceAfterEntry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spliceAfterEntry" ((PList) (PVar "buf")) (EVar "buf"))
(DFunDef false "spliceAfterEntry" ((PVar "newestFirst") (PVar "buf")) (EApp (EApp (EApp (EVar "spliceGo") (EVar "newestFirst")) (EVar "buf")) (EListLit)))
(DTypeSig false "spliceGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceGo" (PWild (PList) PWild) (EApp (EVar "panic") (ELit (LString "internal error: define has no entry label"))))
(DFunDef false "spliceGo" ((PVar "newestFirst") (PCons (PVar "l") (PVar "rest")) (PVar "acc")) (EIf (EBinOp "==" (EVar "l") (ELit (LString "entry:"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "reverseL") (EVar "acc")) (EVar "newestFirst")) (EBinOp "::" (EVar "l") (EVar "rest"))) (EApp (EApp (EApp (EVar "spliceGo") (EVar "newestFirst")) (EVar "rest")) (EBinOp "::" (EVar "l") (EVar "acc")))))
(DTypeSig true "declareForeign" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "declareForeign" ((PVar "e")) (EMatch (EFieldAccess (EFieldAccess (EVar "e") "input") "unitInput") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "unit")) () (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EApp (EVar "markScope") (EVar "e"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "unit") "unitForeign") "ufSymbols")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "proto")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "declaredForeign")) (EBinOp "::" (EVar "name") (EUnOp "!" (EFieldAccess (EVar "e") "declaredForeign"))))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Generated") (EVar "name"))) (EVar "proto")) (EVar "moduleOrigin")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EMatch (EVar "proto") (arm (PCon "DataProto" (PVar "ty")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = external global "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))) (arm (PCon "FuncProto" PWild PWild PWild PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "declare ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "proto")))) (ELit (LString "")))))))))))) (EApp (EVar "waitingNames") (EUnOp "!" (EFieldAccess (EVar "e") "symbols")))))))))
(DTypeSig true "packageLinkage" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "packageLinkage" ((PVar "e") (PVar "kind")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EVar "kind")))
(DTypeSig true "sharedLinkage" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "sharedLinkage" ((PVar "e") (PVar "kind")) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EBinOp "++" (EBinOp "++" (ELit (LString "weak ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EApp (EVar "packageLinkage") (EVar "e")) (EVar "kind"))))
(DTypeSig false "defineHead" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "defineHead" ((PVar "e")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfWhole")) (EApp (EVar "not") (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")))) (ELit (LString "define internal")) (ELit (LString "define"))))
(DTypeSig false "defineHeadAt" (TyFun (TyCon "Emit") (TyFun (TyCon "DefineSite") (TyCon "String"))))
(DFunDef false "defineHeadAt" ((PVar "e") (PCon "LiftedDefine")) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (ELit (LString "define internal")) (EApp (EVar "defineHead") (EVar "e"))))
(DFunDef false "defineHeadAt" ((PVar "e") (PCon "TopLevelDefine")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "bindLinkage")) (arm (PLit (LString "")) () (EApp (EVar "defineHead") (EVar "e"))) (arm (PVar "head") () (EVar "head"))))
(DTypeSig true "emitAsDeclares" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "emitAsDeclares" ((PVar "e") (PVar "act")) (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EApp (EVar "bufRef") (EVar "e")) "value")) (DoLet false false (PVar "outer") (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "hiddenDefines")) (EApp (EVar "Some") (EListLit)))) (DoExpr (EApp (EVar "act") (ELit LUnit))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "optionOr") (EListLit)) (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "hiddenDefines")) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "sym") (PVar "proto"))) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EVar "sym")) (EVar "proto")))))) (EApp (EVar "reverseL") (EVar "walked"))))))
(DTypeSig true "emitLines" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitLines" ((PVar "e") (PVar "lines")) (EApp (EApp (EVar "each") (EApp (EVar "emit") (EVar "e"))) (EVar "lines")))
(DTypeSig true "runtimeName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeName" ((PVar "e") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "e") "externFacts")) (EVar "symbol"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindingOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "ClauseReturn" true) (mem "Emit" false) (mem "bufRef" false) (mem "lamsRef" false) (mem "emitHalfWhole" false) (mem "packageMode" false) (mem "toldOrigin" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "declareSymbol" false) (mem "defineSymbol" false) (mem "prototypeText" false) (mem "unresolved" false) (mem "waitingNames" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true) (mem "currentDefine" false) (mem "enterDefine" false))))
(DUse false (UseGroup ("backend" "llvm_word_places") ((mem "placedParams" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseAlias ("types" "symbol_origins") "SO"))
(DTypeSig true "fnAttrs" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fnAttrs" ((PVar "e") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "e") "input") "noInlineFns")) (arm (PCon "Some" PWild) () (ELit (LString " noinline"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "freshId" (TyFun (TyCon "Emit") (TyCon "Int")))
(DFunDef false "freshId" ((PVar "e")) (EApp (EApp (EVar "nextOfCounter") (EVar "e")) (EApp (EVar "scopeWord") (EVar "e"))))
(DTypeSig false "nextOfCounter" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "nextOfCounter" ((PVar "e") (PVar "k")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "e") "counter0")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "e") "counters"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "counters")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EUnOp "!" (EFieldAccess (EVar "e") "counters"))))) (DoExpr (EVar "n"))))
(DTypeSig true "scopeWord" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "scopeWord" ((PVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "curModule")))
(DTypeSig true "generatedName" (TyFun (TyCon "Emit") (TyFun (TyCon "LN.GeneratedFamily") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "generatedName" ((PVar "e") (PVar "family") (PVar "subject")) (EBlock (DoLet false false (PVar "ordinal") (EMatch (EVar "family") (arm (PCon "LN.GenDataCell") () (EApp (EApp (EVar "nextOfCounter") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "scopeWord") (EVar "e")))) (ELit (LString "|data"))))) (arm PWild () (EApp (EVar "freshId") (EVar "e"))))) (DoExpr (EApp (EVar "LN.llvmName") (EApp (EApp (EApp (EApp (EVar "LN.LGeneratedName") (EVar "family")) (EApp (EVar "scopeWord") (EVar "e"))) (EVar "subject")) (EVar "ordinal"))))))
(DTypeSig true "scopeProgram" (TyCon "String"))
(DFunDef false "scopeProgram" () (ELit (LString "program")))
(DTypeSig true "scopeImage" (TyCon "String"))
(DFunDef false "scopeImage" () (ELit (LString "image")))
(DTypeSig true "setScope" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "setScope" ((PVar "e") (PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curModule")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "bindLinkage")) (ELit (LString ""))))))
(DTypeSig true "withProgramScope" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "withProgramScope" ((PVar "e") (PVar "act")) (EApp (EApp (EApp (EVar "withScope") (EVar "e")) (EVar "scopeProgram")) (EVar "act")))
(DTypeSig true "withScope" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "withScope" ((PVar "e") (PVar "scope") (PVar "act")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "curModule"))) (DoLet false false (PVar "linkage") (EUnOp "!" (EFieldAccess (EVar "e") "bindLinkage"))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scope"))) (DoExpr (EApp (EVar "act") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "bindLinkage")) (EVar "linkage")))))
(DTypeSig true "setScopeOfBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "setScopeOfBind" ((PVar "e") (PVar "bind")) (EMatch (EFieldAccess (EVar "e") "symbolOrigins") (arm (PCon "None") () (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (arm (PCon "Some" (PVar "origins")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "bind")) (EFieldAccess (EVar "origins") "functions")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: missing symbol origin for ")) (EVar "bind")))) (arm (PCon "Some" (PVar "origin")) () (EBlock (DoExpr (EMatch (EApp (EApp (EVar "SO.ownerModule") (EFieldAccess (EVar "origins") "functions")) (EVar "bind")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EVar "setScope") (EVar "e")) (EBinOp "++" (ELit (LString "module.")) (EApp (EVar "encodeComponent") (EVar "mid"))))) (arm (PCon "None") () (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "bindLinkage")) (EApp (EApp (EVar "unitLinkage") (EFieldAccess (EVar "e") "input")) (EVar "origin"))))))))))
(DTypeSig true "unitLinkage" (TyFun (TyCon "EmitInput") (TyFun (TyCon "SO.SymbolOrigin") (TyCon "String"))))
(DFunDef false "unitLinkage" ((PVar "input") (PVar "origin")) (EIf (EApp (EVar "unitMode") (EVar "input")) (EMatch (EVar "origin") (arm (PCon "SO.GeneratedOrigin" (PLit (LString "lifted-local")) PWild) () (ELit (LString "define internal"))) (arm PWild () (ELit (LString "")))) (ELit (LString ""))))
(DTypeSig false "markScope" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "markScope" ((PVar "e")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-module ")) (EApp (EVar "$core.display") (EUnOp "!" (EFieldAccess (EVar "e") "curModule")))) (ELit (LString "")))))
(DTypeSig true "freshLocal" (TyFun (TyCon "Emit") (TyCon "Int")))
(DFunDef false "freshLocal" ((PVar "e")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "e") "defineCounter"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defineCounter")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig true "freshReg" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "freshReg" ((PVar "e")) (EBinOp "++" (ELit (LString "%t")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))))
(DData Private "DefScope" () ((variant "DefScope" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int")))) (TyCon "TrmcCtx") (TyCon "GDispCtx") (TyCon "ClauseReturn") (TyCon "CallModifier") (TyCon "String")))) ())
(DTypeSig true "beginDefine" (TyFun (TyCon "Emit") (TyCon "DefScope")))
(DFunDef false "beginDefine" ((PVar "e")) (EBlock (DoLet false false (PVar "saved") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefScope") (EUnOp "!" (EFieldAccess (EVar "e") "defineCounter"))) (EUnOp "!" (EFieldAccess (EVar "e") "entryLines"))) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy"))) (EUnOp "!" (EFieldAccess (EVar "e") "directFn"))) (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx"))) (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx"))) (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (EUnOp "!" (EFieldAccess (EVar "e") "nativeCallModifier"))) (EApp (EVar "currentDefine") (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))))) (DoExpr (EApp (EVar "markScope") (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defineCounter")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "directFn")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "TrmcOff"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "GDispOff"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "JoinValue"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "OrdinaryCall"))) (DoExpr (EVar "saved"))))
(DTypeSig true "endDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "DefScope") (TyCon "Unit"))))
(DFunDef false "endDefine" ((PVar "e") (PCon "DefScope" (PVar "n") (PVar "al") (PVar "rt") (PVar "df") (PVar "trmc") (PVar "gd") (PVar "st") (PVar "modifier") (PVar "caller"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "coverage")) (EApp (EApp (EVar "enterDefine") (EVar "caller")) (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defineCounter")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EVar "al"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closureRetTy")) (EVar "rt"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "directFn")) (EVar "df"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "trmc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "gd"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "st"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "modifier")))))
(DTypeSig true "liftDefine" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "liftDefine" ((PVar "e") (PVar "act")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EApp (EVar "bufRef") (EVar "e")))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EListLit))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EVar "act") (ELit LUnit))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "lamsRef") (EVar "e"))) (EBinOp "++" (EUnOp "!" (EApp (EVar "bufRef") (EVar "e"))) (EUnOp "!" (EApp (EVar "lamsRef") (EVar "e")))))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EVar "saved")))))
(DTypeSig true "emit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emit" ((PVar "e") (PVar "line")) (ELet false (PVar "buf") (EFieldAccess (EVar "e") "buf") (EApp (EApp (EVar "$setRef") (EVar "buf")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "buf"))))))
(DTypeSig true "registerL" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))) (TyCon "Unit"))))
(DFunDef false "registerL" ((PVar "e") (PVar "step")) (EMatch (EApp (EVar "step") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (arm (PCon "Ok" (PVar "reg")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symbols")) (EVar "reg"))) (arm (PCon "Err" (PVar "d")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symbolDefects")) (EBinOp "::" (EVar "d") (EUnOp "!" (EFieldAccess (EVar "e") "symbolDefects")))))))
(DData Public "DefineSite" () ((variant "TopLevelDefine" (ConPos)) (variant "LiftedDefine" (ConPos))) ())
(DTypeSig true "defineHeader" (TyFun (TyCon "Emit") (TyFun (TyCon "DefineSite") (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyCon "Unit"))))))
(DFunDef false "defineHeader" ((PVar "e") (PVar "site") (PVar "sym") (PVar "proto")) (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (EApp (EApp (EVar "defineHeadAt") (EVar "e")) (EVar "site"))) (EVar "site")) (EVar "sym")) (EVar "proto")))
(DTypeSig true "defineHeaderAs" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "DefineSite") (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyCon "Unit")))))))
(DFunDef false "defineHeaderAs" ((PVar "e") (PVar "head") (PVar "site") (PVar "sym") (PVar "given")) (EBlock (DoLet false false (PVar "origin") (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))) (DoLet false false (PTuple (PVar "proto") (PVar "restored")) (EApp (EVar "placedProto") (EVar "given"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "restored")) (EUnOp "!" (EFieldAccess (EVar "e") "entryLines"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "coverage")) (EApp (EApp (EVar "enterDefine") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "coverage"))))) (DoExpr (EMatch (ETuple (EVar "site") (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines"))) (arm (PTuple (PCon "TopLevelDefine") (PCon "Some" (PVar "walked"))) () (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EVar "proto")) (EVar "origin")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "hiddenDefines")) (EApp (EVar "Some") (EBinOp "::" (ETuple (EVar "sym") (EVar "proto")) (EVar "walked"))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EVar "proto")) (EVar "origin")))) (DoExpr (EIf (EBinOp "==" (EVar "head") (ELit (LString "define internal"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "internalDefines")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "internalDefines")))) (EIf (EApp (EApp (EVar "toldOrigin") (EFieldAccess (EVar "e") "input")) (EVar "origin")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "exported")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "exported")))) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "keptSymbols")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "keptSymbols")))) (ELit LUnit))))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "sym")) (EVar "proto")))) (ELit (LString " {")))))))
(DTypeSig false "placedProto" (TyFun (TyCon "Prototype") (TyTuple (TyCon "Prototype") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedProto" ((PCon "FuncProto" (PCon "TailCC") (PVar "ret") (PVar "ps") (PVar "attrs"))) (EBlock (DoLet false false (PTuple (PVar "placed") (PVar "restored")) (EApp (EVar "placedParams") (EVar "ps"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (EVar "ret")) (EVar "placed")) (EVar "attrs")) (EVar "restored")))))
(DFunDef false "placedProto" ((PVar "proto")) (ETuple (EVar "proto") (EListLit)))
(DTypeSig true "moduleOrigin" (TyCon "SymbolOrigin"))
(DFunDef false "moduleOrigin" () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "setSymOrigin" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "setSymOrigin" ((PVar "e") (PVar "name") (PVar "loc")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "loc"))))
(DTypeSig true "symbolDefectsL" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "symbolDefectsL" ((PVar "e") (PVar "closed")) (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "symbolDefects"))) (EIf (EVar "closed") (EApp (EVar "unresolved") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EListLit))))
(DTypeSig true "emitEntryAlloca" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitEntryAlloca" ((PVar "e") (PVar "line")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EBinOp "::" (EVar "line") (EUnOp "!" (EFieldAccess (EVar "e") "entryLines")))))
(DTypeSig true "closeDefine" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "closeDefine" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "buf")) (EApp (EApp (EVar "spliceAfterEntry") (EUnOp "!" (EFieldAccess (EVar "e") "entryLines"))) (EUnOp "!" (EFieldAccess (EVar "e") "buf"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "entryLines")) (EListLit))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "}"))))))
(DTypeSig false "spliceAfterEntry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spliceAfterEntry" ((PList) (PVar "buf")) (EVar "buf"))
(DFunDef false "spliceAfterEntry" ((PVar "newestFirst") (PVar "buf")) (EApp (EApp (EApp (EVar "spliceGo") (EVar "newestFirst")) (EVar "buf")) (EListLit)))
(DTypeSig false "spliceGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceGo" (PWild (PList) PWild) (EApp (EVar "panic") (ELit (LString "internal error: define has no entry label"))))
(DFunDef false "spliceGo" ((PVar "newestFirst") (PCons (PVar "l") (PVar "rest")) (PVar "acc")) (EIf (EBinOp "==" (EVar "l") (ELit (LString "entry:"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "reverseL") (EVar "acc")) (EVar "newestFirst")) (EBinOp "::" (EVar "l") (EVar "rest"))) (EApp (EApp (EApp (EVar "spliceGo") (EVar "newestFirst")) (EVar "rest")) (EBinOp "::" (EVar "l") (EVar "acc")))))
(DTypeSig true "declareForeign" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "declareForeign" ((PVar "e")) (EMatch (EFieldAccess (EFieldAccess (EVar "e") "input") "unitInput") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "unit")) () (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EApp (EVar "markScope") (EVar "e"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "unit") "unitForeign") "ufSymbols")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "proto")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "declaredForeign")) (EBinOp "::" (EVar "name") (EUnOp "!" (EFieldAccess (EVar "e") "declaredForeign"))))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Generated") (EVar "name"))) (EVar "proto")) (EVar "moduleOrigin")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EMatch (EVar "proto") (arm (PCon "DataProto" (PVar "ty")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = external global "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))) (arm (PCon "FuncProto" PWild PWild PWild PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "declare ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "proto")))) (ELit (LString "")))))))))))) (EApp (EVar "waitingNames") (EUnOp "!" (EFieldAccess (EVar "e") "symbols")))))))))
(DTypeSig true "packageLinkage" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "packageLinkage" ((PVar "e") (PVar "kind")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EVar "kind")))
(DTypeSig true "sharedLinkage" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "sharedLinkage" ((PVar "e") (PVar "kind")) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EBinOp "++" (EBinOp "++" (ELit (LString "weak ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EApp (EVar "packageLinkage") (EVar "e")) (EVar "kind"))))
(DTypeSig false "defineHead" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "defineHead" ((PVar "e")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfWhole")) (EApp (EVar "not") (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")))) (ELit (LString "define internal")) (ELit (LString "define"))))
(DTypeSig false "defineHeadAt" (TyFun (TyCon "Emit") (TyFun (TyCon "DefineSite") (TyCon "String"))))
(DFunDef false "defineHeadAt" ((PVar "e") (PCon "LiftedDefine")) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (ELit (LString "define internal")) (EApp (EVar "defineHead") (EVar "e"))))
(DFunDef false "defineHeadAt" ((PVar "e") (PCon "TopLevelDefine")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "bindLinkage")) (arm (PLit (LString "")) () (EApp (EVar "defineHead") (EVar "e"))) (arm (PVar "head") () (EVar "head"))))
(DTypeSig true "emitAsDeclares" (TyFun (TyCon "Emit") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "emitAsDeclares" ((PVar "e") (PVar "act")) (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EApp (EVar "bufRef") (EVar "e")) "value")) (DoLet false false (PVar "outer") (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "hiddenDefines")) (EApp (EVar "Some") (EListLit)))) (DoExpr (EApp (EVar "act") (ELit LUnit))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "optionOr") (EListLit)) (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "hiddenDefines")) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EVar "saved"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "sym") (PVar "proto"))) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EVar "sym")) (EVar "proto")))))) (EApp (EVar "reverseL") (EVar "walked"))))))
(DTypeSig true "emitLines" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitLines" ((PVar "e") (PVar "lines")) (EApp (EApp (EDictApp "each") (EApp (EVar "emit") (EVar "e"))) (EVar "lines")))
(DTypeSig true "runtimeName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeName" ((PVar "e") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "e") "externFacts")) (EVar "symbol"))))
