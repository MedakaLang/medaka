# META
source_lines=376
stages=DESUGAR,MARK
# SOURCE
-- Heap cells of constructors, records and tuples: allocating one, reading and
-- storing its fields, the cell-less `Option` words, and reading the discriminant a
-- switch tests.
--
-- A value is one 64-bit word (compiler/RUNTIME-DESIGN.md §8).  An odd word is an
-- immediate; an even one points to a heap cell of 8-byte words, a header first:
--   Int      (n << 1) | 1
--   Bool     the immediates of 0 and 1; Char, the immediate of its code point
--   Float    [ 2 | the double ]; U64 and I64, the same shape under their own header
--   ADT      [ tag | field0 | field1 .. ], tag = `cellTag`.  A constructor with no
--            field is the immediate of its tag and has no cell.
--   Option   no cell and no tag: `noneWord`, `emitSomeWord`
--   Record   an ADT cell, fields in declaration order
--   Tuple    an ADT cell under the tag of "$tuple"
--   Ref      a one-field cell under the tag of "$ref"
--   Closure  [ arity | code | vector code | capture0 .. ] (`emitClosureAlloc`)
--   Array    [ element count | element0 .. ]
--   String   [ header | byte length | code point count | UTF-8 bytes | NUL ]

import backend.llvm_emit_calls.{rtLine, i64Ops, symRef}
import backend.llvm_emit_ctors.{cellTag}
import backend.llvm_emit_globals.{emitGlobal, registerGlobal}
import backend.llvm_emit_state.{gapU, Emit}
import backend.llvm_emit_text.{withProgramScope, freshLocal, freshReg, emit}
import backend.llvm_emit_types.{LTy(..), DiscRep(..)}
import backend.runtime_layout.{optionNoneWord, optionWordStep}
import backend.trmc_analysis.{lengthS}

-- load the header word (field 0, offset 0 — the closure arity) of a boxed cell.
export
loadHeader : Emit -> String -> String
loadHeader e ptrWord =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{ptrWord} to ptr"
  let f = freshReg e
  emit e "  \{f} = load i64, ptr \{p}"
  f

-- allocate a constructor cell {tag, field…}; the field words are already emitted.
-- Result is the cell pointer as an i64 word, typed LTCon.  A NULLARY constructor
-- (RUNTIME-DESIGN §8.1 / §8.4 decision 1: nullary ctors are immediate/free) does
-- NOT allocate — it is the IMMEDIATE word `(cellTag<<1)|1`, carrying the SAME
-- composite (typeId, ordinal) tag a boxed cell would store in its header, untaggable
-- by `ashr 1`.  This generalises the existing Bool immediate (emitVar True→"3"/
-- False→"1") to every nullary ctor.  The constant operand emits no instructions; a
-- `match` recovers the tag via `loadDiscriminant` (low-bit branch), so construction
-- and the match-head test agree on `cellTag` whether the value is immediate or boxed.
export
emitCtorAlloc : Emit -> String -> List String -> (String, LTy)
emitCtorAlloc _ "None" [] = (noneWord, LTCon)
emitCtorAlloc e "Some" [x] = (emitSomeWord e x, LTCon)
emitCtorAlloc e name [] = (intToString (cellTag e name * 2 + 1), LTCon)
emitCtorAlloc e name fields = (snd (allocCell e (cellTag e name) fields), LTCon)

-- Allocate a cell: its header word, then its field words, which are already emitted.
-- Returns the raw pointer, for a later store, and the word.
export
allocCell : Emit -> Int -> List String -> (String, String)
allocCell e header fields = allocCellOf e header (lengthS fields) fields

-- `allocCell` of a cell of [n] fields of which only the first are given.  The caller
-- stores the rest: `@mdk_alloc_fields` leaves them unspecified.
export
allocCellOf : Emit -> Int -> Int -> List String -> (String, String)
allocCellOf e header n fields =
  let p = freshReg e
  emit
    e
    (rtLine e p "ptr" "mdk_alloc_fields" (i64Ops [intToString (8 * (n + 1))]))
  emit e "  store i64 \{intToString header}, ptr \{p}"
  storeFields e p fields 0
  let w = freshReg e
  emit e "  \{w} = ptrtoint ptr \{p} to i64"
  (p, w)

-- An `Option` has no cell: its words are those `optionNoneWord` in
-- backend/runtime_layout.mdk describes, which `mdk_some`/`mdk_none`
-- (runtime/medaka_rt.c) and the VM (runtime/vm/constructor.c) build too.
-- compiler/RUNTIME-DESIGN.md §8.8 states the rule.  A word does not say whether
-- it is an `Option`, so every test and read below is one the scrutinee's static
-- type has already licensed.
noneWord : String
noneWord = intToString optionNoneWord

-- an i1 register: is `w` the `None` word or a `Some` of one?
emitIsOptionWord : Emit -> String -> String
emitIsOptionWord e w =
  let t = freshReg e
  emit e "  \{t} = and i64 \{w}, \{intToString (optionWordStep - 1)}"
  let c = freshReg e
  emit e "  \{c} = icmp eq i64 \{t}, \{noneWord}"
  c

emitSomeWord : Emit -> String -> String
emitSomeWord e x = match stringToInt x
  Some _ => staticSomeWord x
  None => emitSomeWordOf e x

emitSomeWordOf : Emit -> String -> String
emitSomeWordOf e x =
  let c = emitIsOptionWord e x
  let y = freshReg e
  emit e "  \{y} = add i64 \{x}, \{intToString optionWordStep}"
  let r = freshReg e
  emit e "  \{r} = select i1 \{c}, i64 \{y}, i64 \{x}"
  r

-- the payload of a word known to be a `Some`.
emitSomePayload : Emit -> String -> String
emitSomePayload e w =
  let c = emitIsOptionWord e w
  let y = freshReg e
  emit e "  \{y} = add i64 \{w}, \{intToString (0 - optionWordStep)}"
  let r = freshReg e
  emit e "  \{r} = select i1 \{c}, i64 \{y}, i64 \{w}"
  r

-- `Some` of a word known when the program is compiled.
export
staticSomeWord : String -> String
staticSomeWord w = match stringToInt w
  Some n =>
    if n % optionWordStep == optionNoneWord then
      intToString (n + optionWordStep)
    else
      w
  None => w

-- the fields of a value the test just proved to be constructor `c`.
export
ctorFieldWords : Emit -> String -> String -> Int -> List String
ctorFieldWords e "Some" w 1 = [emitSomePayload e w]
ctorFieldWords e _ w a = loadFields e w a 0

-- field [i] of a value of constructor [owner], "" for a tuple.  A `Some` has no
-- cell to load from (compiler/RUNTIME-DESIGN.md §8.8).
export
fieldWord : Emit -> String -> String -> Int -> String
fieldWord e "Some" w _ = emitSomePayload e w
fieldWord e _ w i = loadField e w i

-- store each field at offset 8*(i+1) (field 0 follows the one-word header).
export
storeFields : Emit -> String -> List String -> Int -> Unit
storeFields e p fields0 i0 = go fields0 i0
  where
    go [] _ = ()
    go (f :: rest) i =
      let fp = freshReg e
      emit
        e
        "  \{fp} = getelementptr i8, ptr \{p}, i64 \{intToString (8 * (i + 1))}"
      emit e "  store i64 \{f}, ptr \{fp}"
      go rest (i + 1)

-- load a cell's tag (header word at offset 0) given the cell's pointer word.
export
loadTag : Emit -> String -> String
loadTag e ptrWord =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{ptrWord} to ptr"
  let t = freshReg e
  emit e "  \{t} = load i64, ptr \{p}"
  t

-- the DISCRIMINANT word a constructor `match` head (and arg-tag dispatch) tests.
-- A value of an ADT type is EITHER an immediate nullary ctor (low bit 1 — its
-- composite (typeId, ordinal) tag rides the payload, recovered by `ashr 1`) OR a
-- boxed pointer to a cell whose header word IS that same composite tag (low bit 0 —
-- `loadTag` it).  A type that mixes the two (e.g. Option = None immediate + Some
-- boxed) means a single scrutinee can be either, so branch on the low bit BEFORE
-- choosing — an immediate must NEVER be dereferenced (`loadTag` on an odd word
-- inttoptr's to a misaligned address and segfaults).  Both arms phi to ONE tag word
-- equal to the `cellTag` the alloc site stamps, so emitConChain/emitTagMatch compare
-- against `cellTag` UNCHANGED: immediate and boxed reps are tag-comparable by
-- construction (RUNTIME-DESIGN §8.1).  loadTag stays the raw boxed-cell load — used
-- directly only where the value is known boxed (array length header).
export
loadDiscriminant : Emit -> String -> String
loadDiscriminant e word =
  let n = intToString (freshLocal e)
  let imm = "discimm" ++ n
  let box = "discbox" ++ n
  let cont = "disccont" ++ n
  let lb = freshReg e
  emit e "  \{lb} = and i64 \{word}, 1"
  let isImm = freshReg e
  emit e "  \{isImm} = icmp eq i64 \{lb}, 1"
  emit e "  br i1 \{isImm}, label %\{imm}, label %\{box}"
  emit e (imm ++ ":")
  let iv = freshReg e
  emit e "  \{iv} = ashr i64 \{word}, 1"
  emit e ("  br label %" ++ cont)
  emit e (box ++ ":")
  let bv = loadTag e word
  emit e ("  br label %" ++ cont)
  emit e (cont ++ ":")
  let d = freshReg e
  emit e "  \{d} = phi i64 [ \{iv}, %\{imm} ], [ \{bv}, %\{box} ]"
  d

-- the cell a guarded boxed load reads INSTEAD of a word that is not a cell
-- pointer, so the load is total without a branch (`loadTagGuarded`).  Its one
-- word holds -1, which no `cellTag` can return — `typeId * ctorTagShift +
-- ordinal` and `reservedTag` are non-negative by construction, True/False are
-- 1/0, and the three sentinel headers ("$tuple"/"$ref"/"$closure") are djb2
-- hashes of short strings — so the loaded "tag" matches no constructor and every
-- test on it falls through to the switch default.
discNoneCell : String
discNoneCell = "mdk_disc_none"

-- define that cell, once per emitted module.  It goes through `emitGlobal` (a
-- `; mdk-module`-MARKED top-level entity) rather than the preamble, because the
-- preamble is copied into EVERY ThinLTO partition and a definition copied that
-- way redefines itself (test/lib/pcg_partition.sh).  `program` scope is the one
-- every whole-program entity already uses; `private` keeps it local, so the two
-- halves of a `--emit-prelude-obj` build can each carry their own.
export
emitDiscNoneCell : Emit -> Unit
emitDiscNoneCell e = withProgramScope e (_ =>
  registerGlobal e False discNoneCell "i64"
  emitGlobal e "@\{discNoneCell} = private unnamed_addr constant i64 -1")

-- the boxed half of `loadDiscriminant`, made TOTAL without a branch: read the
-- header of `word` when `word` really is a cell pointer (low bit 0), and of
-- `discNoneCell` when it is not.  `select` on the POINTER (not on the loaded
-- value) is what keeps the load from ever dereferencing an immediate, which
-- `inttoptr`s to a misaligned address and segfaults.  Branchless on purpose: the
-- guard must not add a value-dependent branch to code that is timing-sensitive.
loadTagGuarded : Emit -> String -> String
loadTagGuarded e word =
  let lb = freshReg e
  emit e "  \{lb} = and i64 \{word}, 1"
  let isBox = freshReg e
  emit e "  \{isBox} = icmp eq i64 \{lb}, 0"
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{word} to ptr"
  let sp = freshReg e
  let none = symRef e discNoneCell
  emit e "  \{sp} = select i1 \{isBox}, ptr \{p}, ptr @\{none}"
  let t = freshReg e
  emit e "  \{t} = load i64, ptr \{sp}"
  t

-- load field `idx` (offset 8*(idx+1)) of a cell given its pointer word.
export
loadField : Emit -> String -> Int -> String
loadField e ptrWord idx =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{ptrWord} to ptr"
  let fp = freshReg e
  emit
    e
    "  \{fp} = getelementptr i8, ptr \{p}, i64 \{intToString (8 * (idx + 1))}"
  let f = freshReg e
  emit e "  \{f} = load i64, ptr \{fp}"
  f

-- load the first `a` fields of a cell as a list of operand words.
loadFields : Emit -> String -> Int -> Int -> List String
loadFields e foc a i0 = go i0
  where
    go i
      | i >= a = []
      | otherwise =
        let f = loadField e foc i
        f :: go (i + 1)

-- A switch head the emitter does not lower.  In `Record` mode the block still has
-- to end, so the text stays well-formed after the gap is logged.
export
gapSwitchHead : Emit -> String -> String -> Unit
gapSwitchHead e slot endL =
  gapU
    e
    "unsupported switch head (constructor / list / tuple / int-literal / unit heads only)"
  emit e ("  store i64 0, ptr " ++ slot)
  emit e ("  br label %" ++ endL)

-- RepTwoSplit's discriminant: the full composite tag, materialised WITHOUT a
-- branch.  The nullary constructor `imm` occupies exactly ONE word — its
-- immediate encoding `cellTag * 2 + 1` — so testing for it is one compare against
-- that constant, no shift and no load.  Everything else routes through the
-- guarded header load, which answers the boxed constructor's own `cellTag` for a
-- real cell of this type, some OTHER type's (globally unique) composite tag for a
-- cell of another type, and `discNoneCell`'s non-tag for a word that is neither.
-- So a value that is not of this type matches NEITHER constructor, and the switch
-- falls to its default.
twoSplitDisc : Emit -> String -> String -> String
twoSplitDisc e imm word =
  let isImm = freshReg e
  let immWord = intToString (cellTag e imm * 2 + 1)
  emit e "  \{isImm} = icmp eq i64 \{word}, \{immWord}"
  let boxed = loadTagGuarded e word
  let d = freshReg e
  emit
    e
    "  \{d} = select i1 \{isImm}, i64 \{intToString (cellTag e imm)}, i64 \{boxed}"
  d

-- emit the discriminant `rep` licenses for scrutinee word `word`, returning the
-- register (or, under RepAllImm, the scrutinee word itself) a test compares
-- against `discExpected`.  EVERY rep is total: a word that is not a value of the
-- rep's own type yields a discriminant no constructor of that type answers to, so
-- the switch falls through to its default rather than taking an arm.  That
-- totality is the whole point — `ctorRepOfRoster`'s proof is derived from the
-- constructor table, and a wrong roster answer must cost a missed optimisation,
-- never a wrong arm or a wild load (`data DiscRep`).
export
discReg : Emit -> DiscRep -> String -> String
-- every ctor is nullary ⇒ every value of the type is ONE immediate word, so the
-- word IS the discriminant: no instruction at all, and a boxed pointer (low bit
-- 0) can equal no immediate constant (low bit 1).
discReg _ RepAllImm word = word
discReg e RepAllBox word = loadTagGuarded e word
discReg e (RepTwoSplit imm) word = twoSplitDisc e imm word
discReg e RepMixed word = loadDiscriminant e word
discReg e RepOption word =
  let c = freshReg e
  emit e "  \{c} = icmp eq i64 \{word}, \{noneWord}"
  let d = freshReg e
  emit e "  \{d} = zext i1 \{c} to i64"
  d

-- the constant a `discReg` register is compared against to test for ctor `c` —
-- the composite `cellTag` the alloc site stamps, except under RepAllImm where the
-- register is the untouched scrutinee word and the constant is therefore `c`'s
-- whole immediate encoding (the same `cellTag * 2 + 1` `emitCtorAlloc` emits).
export
discExpected : Emit -> DiscRep -> String -> String
discExpected e RepAllImm c = intToString (cellTag e c * 2 + 1)
discExpected _ RepOption c = if c == "None" then "1" else "0"
discExpected e _ c = intToString (cellTag e c)

-- The collector's write barrier (runtime/medaka_rt.c, `mdk_gc_generational`),
-- written after a store of `word` into a cell this function did not allocate:
-- the cell at `cell` came out of another cell or was passed in, so a collection
-- may have marked it, and a partial collection traces a marked cell again only
-- when told the cell changed. `setRef` and `arraySetUnsafe` are the two such
-- stores. A function that fills a cell it allocated itself (a constructor, an
-- array builder, a tail-construction hole, the closures of a recursive group)
-- writes no barrier, however many allocations lie between: it holds the cell
-- all the while, and the collector takes every cell a stack holds as changed.
--
-- One call and no test: the runtime's function looks at the word's tag and at
-- the mode, and is inlined when the program is linked. A test written here
-- would put a branch on a stored word into the IR of functions whose source
-- has none (pds/test/constant_time_signing.sh counts them).
export
emitStoreBarrier : Emit -> String -> String -> Unit
emitStoreBarrier e cell word =
  emit e (rtLine e "" "void" "mdk_gc_wb_val" [("ptr", cell), ("i64", word)])

-- the record's words by ordinal: the override when one targets it, else the base's.
export
buildUpdateWords : Emit ->
  String ->
  Int ->
  List (Int, String) ->
  Int ->
  List String
buildUpdateWords e bw n updates i0 = go i0
  where
    go i =
      if i >= n then
        []
      else
        let w = match lookupOrdinal i updates
          Some newWord => newWord
          None => loadField e bw i
        w :: go (i + 1)

lookupOrdinal : Int -> List (Int, String) -> Option String
lookupOrdinal _ [] = None
lookupOrdinal i ((o, w) :: rest) =
  if o == i then Some w else lookupOrdinal i rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "cellTag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "withProgramScope" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "DiscRep" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "optionNoneWord" false) (mem "optionWordStep" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DTypeSig true "loadHeader" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadHeader" ((PVar "e") (PVar "ptrWord")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "f") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EVar "f"))))
(DTypeSig true "emitCtorAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitCtorAlloc" (PWild (PLit (LString "None")) (PList)) (ETuple (EVar "noneWord") (EVar "LTCon")))
(DFunDef false "emitCtorAlloc" ((PVar "e") (PLit (LString "Some")) (PList (PVar "x"))) (ETuple (EApp (EApp (EVar "emitSomeWord") (EVar "e")) (EVar "x")) (EVar "LTCon")))
(DFunDef false "emitCtorAlloc" ((PVar "e") (PVar "name") (PList)) (ETuple (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name")) (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "LTCon")))
(DFunDef false "emitCtorAlloc" ((PVar "e") (PVar "name") (PVar "fields")) (ETuple (EApp (EVar "snd") (EApp (EApp (EApp (EVar "allocCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name"))) (EVar "fields"))) (EVar "LTCon")))
(DTypeSig true "allocCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "allocCell" ((PVar "e") (PVar "header") (PVar "fields")) (EApp (EApp (EApp (EApp (EVar "allocCellOf") (EVar "e")) (EVar "header")) (EApp (EVar "lengthS") (EVar "fields"))) (EVar "fields")))
(DTypeSig true "allocCellOf" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "allocCellOf" ((PVar "e") (PVar "header") (PVar "n") (PVar "fields")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_alloc_fields"))) (EApp (EVar "i64Ops") (EListLit (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "header")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeFields") (EVar "e")) (EVar "p")) (EVar "fields")) (ELit (LInt 0)))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EVar "p") (EVar "w")))))
(DTypeSig false "noneWord" (TyCon "String"))
(DFunDef false "noneWord" () (EApp (EVar "intToString") (EVar "optionNoneWord")))
(DTypeSig false "emitIsOptionWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitIsOptionWord" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "optionWordStep") (ELit (LInt 1)))))) (ELit (LString ""))))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "noneWord"))) (ELit (LString ""))))) (DoExpr (EVar "c"))))
(DTypeSig false "emitSomeWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitSomeWord" ((PVar "e") (PVar "x")) (EMatch (EApp (EVar "stringToInt") (EVar "x")) (arm (PCon "Some" PWild) () (EApp (EVar "staticSomeWord") (EVar "x"))) (arm (PCon "None") () (EApp (EApp (EVar "emitSomeWordOf") (EVar "e")) (EVar "x")))))
(DTypeSig false "emitSomeWordOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitSomeWordOf" ((PVar "e") (PVar "x")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "emitIsOptionWord") (EVar "e")) (EVar "x"))) (DoLet false false (PVar "y") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "optionWordStep")))) (ELit (LString ""))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitSomePayload" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitSomePayload" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "emitIsOptionWord") (EVar "e")) (EVar "w"))) (DoLet false false (PVar "y") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EVar "optionWordStep"))))) (ELit (LString ""))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig true "staticSomeWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "staticSomeWord" ((PVar "w")) (EMatch (EApp (EVar "stringToInt") (EVar "w")) (arm (PCon "Some" (PVar "n")) () (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (EVar "optionWordStep")) (EVar "optionNoneWord")) (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (EVar "optionWordStep"))) (EVar "w"))) (arm (PCon "None") () (EVar "w"))))
(DTypeSig true "ctorFieldWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ctorFieldWords" ((PVar "e") (PLit (LString "Some")) (PVar "w") (PLit (LInt 1))) (EListLit (EApp (EApp (EVar "emitSomePayload") (EVar "e")) (EVar "w"))))
(DFunDef false "ctorFieldWords" ((PVar "e") PWild (PVar "w") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "loadFields") (EVar "e")) (EVar "w")) (EVar "a")) (ELit (LInt 0))))
(DTypeSig true "fieldWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "fieldWord" ((PVar "e") (PLit (LString "Some")) (PVar "w") PWild) (EApp (EApp (EVar "emitSomePayload") (EVar "e")) (EVar "w")))
(DFunDef false "fieldWord" ((PVar "e") PWild (PVar "w") (PVar "i")) (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (EVar "i")))
(DTypeSig true "storeFields" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "storeFields" ((PVar "e") (PVar "p") (PVar "fields0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EApp (EVar "go") (EVar "fields0")) (EVar "i0"))))
(DTypeSig true "loadTag" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadTag" ((PVar "e") (PVar "ptrWord")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EVar "t"))))
(DTypeSig true "loadDiscriminant" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadDiscriminant" ((PVar "e") (PVar "word")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "imm") (EBinOp "++" (ELit (LString "discimm")) (EVar "n"))) (DoLet false false (PVar "box") (EBinOp "++" (ELit (LString "discbox")) (EVar "n"))) (DoLet false false (PVar "cont") (EBinOp "++" (ELit (LString "disccont")) (EVar "n"))) (DoLet false false (PVar "lb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "isImm") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "imm"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "imm") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = ashr i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "cont")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "box") (ELit (LString ":"))))) (DoLet false false (PVar "bv") (EApp (EApp (EVar "loadTag") (EVar "e")) (EVar "word"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "cont")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "cont") (ELit (LString ":"))))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = phi i64 [ "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", %"))) (EApp (EVar "$core.display") (EVar "imm"))) (ELit (LString " ], [ "))) (EApp (EVar "$core.display") (EVar "bv"))) (ELit (LString ", %"))) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString " ]"))))) (DoExpr (EVar "d"))))
(DTypeSig false "discNoneCell" (TyCon "String"))
(DFunDef false "discNoneCell" () (ELit (LString "mdk_disc_none")))
(DTypeSig true "emitDiscNoneCell" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitDiscNoneCell" ((PVar "e")) (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "discNoneCell")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "discNoneCell"))) (ELit (LString " = private unnamed_addr constant i64 -1")))))))))
(DTypeSig false "loadTagGuarded" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadTagGuarded" ((PVar "e") (PVar "word")) (EBlock (DoLet false false (PVar "lb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "isBox") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isBox"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "sp") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "none") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "discNoneCell"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "sp"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "isBox"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "none"))) (ELit (LString ""))))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "sp"))) (ELit (LString ""))))) (DoExpr (EVar "t"))))
(DTypeSig true "loadField" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "loadField" ((PVar "e") (PVar "ptrWord") (PVar "idx")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "idx") (ELit (LInt 1))))))) (ELit (LString ""))))) (DoLet false false (PVar "f") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EVar "f"))))
(DTypeSig false "loadFields" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "loadFields" ((PVar "e") (PVar "foc") (PVar "a") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "a")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "foc")) (EVar "i"))) (DoExpr (EBinOp "::" (EVar "f") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "gapSwitchHead" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "gapSwitchHead" ((PVar "e") (PVar "slot") (PVar "endL")) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "unsupported switch head (constructor / list / tuple / int-literal / unit heads only)")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))
(DTypeSig false "twoSplitDisc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "twoSplitDisc" ((PVar "e") (PVar "imm") (PVar "word")) (EBlock (DoLet false false (PVar "isImm") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "immWord") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "imm")) (ELit (LInt 2))) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "immWord"))) (ELit (LString ""))))) (DoLet false false (PVar "boxed") (EApp (EApp (EVar "loadTagGuarded") (EVar "e")) (EVar "word"))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "imm"))))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "boxed"))) (ELit (LString ""))))) (DoExpr (EVar "d"))))
(DTypeSig true "discReg" (TyFun (TyCon "Emit") (TyFun (TyCon "DiscRep") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "discReg" (PWild (PCon "RepAllImm") (PVar "word")) (EVar "word"))
(DFunDef false "discReg" ((PVar "e") (PCon "RepAllBox") (PVar "word")) (EApp (EApp (EVar "loadTagGuarded") (EVar "e")) (EVar "word")))
(DFunDef false "discReg" ((PVar "e") (PCon "RepTwoSplit" (PVar "imm")) (PVar "word")) (EApp (EApp (EApp (EVar "twoSplitDisc") (EVar "e")) (EVar "imm")) (EVar "word")))
(DFunDef false "discReg" ((PVar "e") (PCon "RepMixed") (PVar "word")) (EApp (EApp (EVar "loadDiscriminant") (EVar "e")) (EVar "word")))
(DFunDef false "discReg" ((PVar "e") (PCon "RepOption") (PVar "word")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "noneWord"))) (ELit (LString ""))))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = zext i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " to i64"))))) (DoExpr (EVar "d"))))
(DTypeSig true "discExpected" (TyFun (TyCon "Emit") (TyFun (TyCon "DiscRep") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "discExpected" ((PVar "e") (PCon "RepAllImm") (PVar "c")) (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c")) (ELit (LInt 2))) (ELit (LInt 1)))))
(DFunDef false "discExpected" (PWild (PCon "RepOption") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "None"))) (ELit (LString "1")) (ELit (LString "0"))))
(DFunDef false "discExpected" ((PVar "e") PWild (PVar "c")) (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))))
(DTypeSig true "emitStoreBarrier" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitStoreBarrier" ((PVar "e") (PVar "cell") (PVar "word")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_gc_wb_val"))) (EListLit (ETuple (ELit (LString "ptr")) (EVar "cell")) (ETuple (ELit (LString "i64")) (EVar "word"))))))
(DTypeSig true "buildUpdateWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "buildUpdateWords" ((PVar "e") (PVar "bw") (PVar "n") (PVar "updates") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EBlock (DoLet false false (PVar "w") (EMatch (EApp (EApp (EVar "lookupOrdinal") (EVar "i")) (EVar "updates")) (arm (PCon "Some" (PVar "newWord")) () (EVar "newWord")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "bw")) (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "lookupOrdinal" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lookupOrdinal" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupOrdinal" ((PVar "i") (PCons (PTuple (PVar "o") (PVar "w")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "o") (EVar "i")) (EApp (EVar "Some") (EVar "w")) (EApp (EApp (EVar "lookupOrdinal") (EVar "i")) (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "cellTag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapU" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "withProgramScope" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "DiscRep" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "optionNoneWord" false) (mem "optionWordStep" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DTypeSig true "loadHeader" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadHeader" ((PVar "e") (PVar "ptrWord")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "f") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EVar "f"))))
(DTypeSig true "emitCtorAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitCtorAlloc" (PWild (PLit (LString "None")) (PList)) (ETuple (EVar "noneWord") (EVar "LTCon")))
(DFunDef false "emitCtorAlloc" ((PVar "e") (PLit (LString "Some")) (PList (PVar "x"))) (ETuple (EApp (EApp (EVar "emitSomeWord") (EVar "e")) (EVar "x")) (EVar "LTCon")))
(DFunDef false "emitCtorAlloc" ((PVar "e") (PVar "name") (PList)) (ETuple (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name")) (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "LTCon")))
(DFunDef false "emitCtorAlloc" ((PVar "e") (PVar "name") (PVar "fields")) (ETuple (EApp (EVar "snd") (EApp (EApp (EApp (EVar "allocCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name"))) (EVar "fields"))) (EVar "LTCon")))
(DTypeSig true "allocCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "allocCell" ((PVar "e") (PVar "header") (PVar "fields")) (EApp (EApp (EApp (EApp (EVar "allocCellOf") (EVar "e")) (EVar "header")) (EApp (EVar "lengthS") (EVar "fields"))) (EVar "fields")))
(DTypeSig true "allocCellOf" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "allocCellOf" ((PVar "e") (PVar "header") (PVar "n") (PVar "fields")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_alloc_fields"))) (EApp (EVar "i64Ops") (EListLit (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "header")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeFields") (EVar "e")) (EVar "p")) (EVar "fields")) (ELit (LInt 0)))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EVar "p") (EVar "w")))))
(DTypeSig false "noneWord" (TyCon "String"))
(DFunDef false "noneWord" () (EApp (EVar "intToString") (EVar "optionNoneWord")))
(DTypeSig false "emitIsOptionWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitIsOptionWord" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "optionWordStep") (ELit (LInt 1)))))) (ELit (LString ""))))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "noneWord"))) (ELit (LString ""))))) (DoExpr (EVar "c"))))
(DTypeSig false "emitSomeWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitSomeWord" ((PVar "e") (PVar "x")) (EMatch (EApp (EVar "stringToInt") (EVar "x")) (arm (PCon "Some" PWild) () (EApp (EVar "staticSomeWord") (EVar "x"))) (arm (PCon "None") () (EApp (EApp (EVar "emitSomeWordOf") (EVar "e")) (EVar "x")))))
(DTypeSig false "emitSomeWordOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitSomeWordOf" ((PVar "e") (PVar "x")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "emitIsOptionWord") (EVar "e")) (EVar "x"))) (DoLet false false (PVar "y") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "optionWordStep")))) (ELit (LString ""))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitSomePayload" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitSomePayload" ((PVar "e") (PVar "w")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "emitIsOptionWord") (EVar "e")) (EVar "w"))) (DoLet false false (PVar "y") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EVar "optionWordStep"))))) (ELit (LString ""))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig true "staticSomeWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "staticSomeWord" ((PVar "w")) (EMatch (EApp (EVar "stringToInt") (EVar "w")) (arm (PCon "Some" (PVar "n")) () (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (EVar "optionWordStep")) (EVar "optionNoneWord")) (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (EVar "optionWordStep"))) (EVar "w"))) (arm (PCon "None") () (EVar "w"))))
(DTypeSig true "ctorFieldWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ctorFieldWords" ((PVar "e") (PLit (LString "Some")) (PVar "w") (PLit (LInt 1))) (EListLit (EApp (EApp (EVar "emitSomePayload") (EVar "e")) (EVar "w"))))
(DFunDef false "ctorFieldWords" ((PVar "e") PWild (PVar "w") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "loadFields") (EVar "e")) (EVar "w")) (EVar "a")) (ELit (LInt 0))))
(DTypeSig true "fieldWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "fieldWord" ((PVar "e") (PLit (LString "Some")) (PVar "w") PWild) (EApp (EApp (EVar "emitSomePayload") (EVar "e")) (EVar "w")))
(DFunDef false "fieldWord" ((PVar "e") PWild (PVar "w") (PVar "i")) (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (EVar "i")))
(DTypeSig true "storeFields" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "storeFields" ((PVar "e") (PVar "p") (PVar "fields0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EApp (EVar "go") (EVar "fields0")) (EVar "i0"))))
(DTypeSig true "loadTag" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadTag" ((PVar "e") (PVar "ptrWord")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EVar "t"))))
(DTypeSig true "loadDiscriminant" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadDiscriminant" ((PVar "e") (PVar "word")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "imm") (EBinOp "++" (ELit (LString "discimm")) (EVar "n"))) (DoLet false false (PVar "box") (EBinOp "++" (ELit (LString "discbox")) (EVar "n"))) (DoLet false false (PVar "cont") (EBinOp "++" (ELit (LString "disccont")) (EVar "n"))) (DoLet false false (PVar "lb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "isImm") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "imm"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "imm") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = ashr i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "cont")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "box") (ELit (LString ":"))))) (DoLet false false (PVar "bv") (EApp (EApp (EVar "loadTag") (EVar "e")) (EVar "word"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "cont")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "cont") (ELit (LString ":"))))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = phi i64 [ "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", %"))) (EApp (EVar "$core.display") (EVar "imm"))) (ELit (LString " ], [ "))) (EApp (EVar "$core.display") (EVar "bv"))) (ELit (LString ", %"))) (EApp (EVar "$core.display") (EVar "box"))) (ELit (LString " ]"))))) (DoExpr (EVar "d"))))
(DTypeSig false "discNoneCell" (TyCon "String"))
(DFunDef false "discNoneCell" () (ELit (LString "mdk_disc_none")))
(DTypeSig true "emitDiscNoneCell" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitDiscNoneCell" ((PVar "e")) (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "discNoneCell")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "discNoneCell"))) (ELit (LString " = private unnamed_addr constant i64 -1")))))))))
(DTypeSig false "loadTagGuarded" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadTagGuarded" ((PVar "e") (PVar "word")) (EBlock (DoLet false false (PVar "lb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "isBox") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isBox"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "lb"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "sp") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "none") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "discNoneCell"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "sp"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "isBox"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "none"))) (ELit (LString ""))))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "sp"))) (ELit (LString ""))))) (DoExpr (EVar "t"))))
(DTypeSig true "loadField" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "loadField" ((PVar "e") (PVar "ptrWord") (PVar "idx")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "idx") (ELit (LInt 1))))))) (ELit (LString ""))))) (DoLet false false (PVar "f") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EVar "f"))))
(DTypeSig false "loadFields" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "loadFields" ((PVar "e") (PVar "foc") (PVar "a") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "a")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "foc")) (EVar "i"))) (DoExpr (EBinOp "::" (EVar "f") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "gapSwitchHead" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "gapSwitchHead" ((PVar "e") (PVar "slot") (PVar "endL")) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "unsupported switch head (constructor / list / tuple / int-literal / unit heads only)")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))
(DTypeSig false "twoSplitDisc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "twoSplitDisc" ((PVar "e") (PVar "imm") (PVar "word")) (EBlock (DoLet false false (PVar "isImm") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "immWord") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "imm")) (ELit (LInt 2))) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "immWord"))) (ELit (LString ""))))) (DoLet false false (PVar "boxed") (EApp (EApp (EVar "loadTagGuarded") (EVar "e")) (EVar "word"))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "isImm"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "imm"))))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "boxed"))) (ELit (LString ""))))) (DoExpr (EVar "d"))))
(DTypeSig true "discReg" (TyFun (TyCon "Emit") (TyFun (TyCon "DiscRep") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "discReg" (PWild (PCon "RepAllImm") (PVar "word")) (EVar "word"))
(DFunDef false "discReg" ((PVar "e") (PCon "RepAllBox") (PVar "word")) (EApp (EApp (EVar "loadTagGuarded") (EVar "e")) (EVar "word")))
(DFunDef false "discReg" ((PVar "e") (PCon "RepTwoSplit" (PVar "imm")) (PVar "word")) (EApp (EApp (EApp (EVar "twoSplitDisc") (EVar "e")) (EVar "imm")) (EVar "word")))
(DFunDef false "discReg" ((PVar "e") (PCon "RepMixed") (PVar "word")) (EApp (EApp (EVar "loadDiscriminant") (EVar "e")) (EVar "word")))
(DFunDef false "discReg" ((PVar "e") (PCon "RepOption") (PVar "word")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "noneWord"))) (ELit (LString ""))))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = zext i1 "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " to i64"))))) (DoExpr (EVar "d"))))
(DTypeSig true "discExpected" (TyFun (TyCon "Emit") (TyFun (TyCon "DiscRep") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "discExpected" ((PVar "e") (PCon "RepAllImm") (PVar "c")) (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c")) (ELit (LInt 2))) (ELit (LInt 1)))))
(DFunDef false "discExpected" (PWild (PCon "RepOption") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "None"))) (ELit (LString "1")) (ELit (LString "0"))))
(DFunDef false "discExpected" ((PVar "e") PWild (PVar "c")) (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))))
(DTypeSig true "emitStoreBarrier" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitStoreBarrier" ((PVar "e") (PVar "cell") (PVar "word")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_gc_wb_val"))) (EListLit (ETuple (ELit (LString "ptr")) (EVar "cell")) (ETuple (ELit (LString "i64")) (EVar "word"))))))
(DTypeSig true "buildUpdateWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "buildUpdateWords" ((PVar "e") (PVar "bw") (PVar "n") (PVar "updates") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EBlock (DoLet false false (PVar "w") (EMatch (EApp (EApp (EVar "lookupOrdinal") (EVar "i")) (EVar "updates")) (arm (PCon "Some" (PVar "newWord")) () (EVar "newWord")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "bw")) (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "lookupOrdinal" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lookupOrdinal" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupOrdinal" ((PVar "i") (PCons (PTuple (PVar "o") (PVar "w")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "o") (EVar "i")) (EApp (EVar "Some") (EVar "w")) (EApp (EApp (EVar "lookupOrdinal") (EVar "i")) (EVar "rest"))))
