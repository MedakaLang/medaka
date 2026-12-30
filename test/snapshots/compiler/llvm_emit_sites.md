# META
source_lines=255
stages=DESUGAR,MARK
# SOURCE
-- Trap sites: the packed source position a trap reports, the table of files it
-- indexes, and the calls that abort at one.

import backend.emit_support.{
  ftLabelOf, labelFallthrough, appSourceLoc, siteLiteralLocOf
}
import backend.llvm_emit_boxes.{tagInt}
import backend.llvm_emit_calls.{rtLine, i64Ops}
import backend.llvm_emit_globals.{registerGlobal}
import backend.llvm_emit_literals.{emitLit, cStringParts}
import backend.llvm_emit_state.{
  gapE, gapU, gapStr, Emit, identityOf, emitHalfPrelude, packageMode,
  libraryHalf, unitMode
}
import backend.llvm_emit_text.{
  scopeProgram, freshReg, emit, registerL, sharedLinkage
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_preamble.{runtimePrototype, siteTrapDecl}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{LlvmSymbol(..), declareSymbol, prototypeText}
import backend.package_identity.{packageRangeToken, packSite}
import frontend.ast.{Lit(..), Loc}
import ir.core_ir.{CExpr, FailSite(..), siteRefOf}
import support.ordmap.{omInsert, omHasKey, omFromNames, omEmpty, omKeys}
import support.util.{
  reverseL, listLen, contains, startsWith, joinWith, splitOnChar
}

-- lower the fall-through sentinel: a LABELLED one branches to the next clause's
-- block; a BARE one (single-clause fn, or a sentinel under a CLam, which
-- labelFallthrough deliberately does not enter) has no next clause, so the guard
-- chain is non-exhaustive → @mdk_nonexhaustive_match, the same abort the interpreter
-- and the EMatch decision tree raise for an unmatched scrutinee.  `@mdk_nonexhaustive_match`
-- is not a terminator, so the caller's store+branch stays well-formed; the `br` path
-- leaves them in a dead anonymous block, which LLVM discards.
-- A sentinel labelled with `siteFtLabel` instead aborts at the site it names:
-- the guards of a function's last clause failed, and its first clause is where
-- `medaka run` reports that.
export
emitFallthrough : Emit -> String -> (String, LTy)
emitFallthrough e fname = match ftLabelOf fname
  Some lbl =>
    let _ =
      if startsWith "@" lbl then
        emitTrapCall
          e
          "mdk_nonexhaustive_match"
          []
          (stringSlice 1 (stringLength lbl) lbl)
      else
        emit e ("  br label %" ++ lbl)
    ("0", LTInt)
  None =>
    emit e (rtLine e "" "void" "mdk_nonexhaustive_match" [])
    ("0", LTInt)

-- The fall-through label of a function's LAST clause: its packed first-clause
-- [site] behind an `@`, which no block label starts with, or "" (leave the
-- sentinel bare) when the site is unlocated.
export
siteFtLabel : Emit -> Loc -> String
siteFtLabel e site =
  let imm = siteImm e site
  if imm == "0" then "" else "@" ++ imm

-- a single-clause body whose guards fall through to its function's [site].
export
siteFtBody : Emit -> Loc -> CExpr -> CExpr
siteFtBody e site body = match siteFtLabel e site
  "" => body
  lbl => labelFallthrough body lbl

-- A located trap calls the `_at` twin of its runtime abort with one more
-- argument, the packed site `file << 44 | line << 20 | col` (16, 24 and
-- 20 bits), where `file` is an id in the program's `@mdk_binary_sites` table.
-- The runtime prints `file:line:col: ` before the abort's own line.  A site of 0
-- means no location and calls the plain abort, so an unlocated program's IR is
-- what it was.

-- The packed site of [l], or "0" when [l] names no file, is the placeholder span,
-- or does not fit its fields.  The prelude half defines no table of its own.
export
siteImm : Emit -> Loc -> String
siteImm e l = match siteRefOf l
  Some (table, index) =>
    let symbol = LN.llvmName (LN.LSiteTable table)
    e.siteRefs := omInsert symbol () !e.siteRefs
    "\{siteRefMark}\{intToString index} \{symbol}"
  None => intToString (sitePacked e l)

-- What a site that is a reference into a site table starts with where an
-- immediate would stand: `siteOperand` loads it.  No immediate holds a letter.
siteRefMark : String
siteRefMark = "ref "

-- The i64 operand of the packed [site] in a call: the immediate, or the word a
-- reference into a site table loads.  A body another unit handed on carries
-- such references (`ir.core_ir.siteRef`), and the table is that unit's.
export
siteOperand : Emit -> String -> String
siteOperand e site =
  if startsWith siteRefMark site then match splitOnChar ' ' site
    [_, index, symbol] =>
      let reg = freshReg e
      emit
        e
        "  \{reg} = load i64, ptr getelementptr inbounds (i64, ptr @\{symbol}, i64 \{index})"
      reg
    _ => gapStr e ("malformed site reference: " ++ site)
  else
    site

-- A unit's site tables, and the `declare` of each table of another unit its
-- text loads from.  Entry n of a table is the packed site of the n-th location
-- a handed-on body refers to.
export
siteTableLines : Emit -> List String
siteTableLines e = match e.input.unitInput
  None => []
  Some unit =>
    let linkage = sharedLinkage e "constant"
    let own =
      map
        ((table, sites) =>
          let symbol = LN.llvmName (LN.LSiteTable table)
          let words = map (l => "i64 " ++ intToString (sitePacked e l)) sites
          (
            symbol,
            "@\{symbol} = \{linkage} [\{intToString (listLen sites)} x i64] [\{joinWith ", " words}]",
          ))
        unit.unitSites
    let defined = omFromNames (map fst own) omEmpty
    map snd own
      ++ map
        (symbol => "@\{symbol} = external constant [0 x i64]")
        (filter (symbol => not (omHasKey symbol defined)) (omKeys !e.siteRefs))

sitePacked : Emit -> Loc -> Int
sitePacked e loc =
  if e.input.emitHalf == emitHalfPrelude then
    0
  else
    let start = packSite (identityOf e) loc
    match e.packageSites
      None => start
      Some sites => packageRangeToken sites start loc

-- Native packed sites retain the start of the literal's full source range.
export
emitSiteLiteral : Emit -> List CExpr -> (String, LTy)
emitSiteLiteral e args = match siteLiteralLocOf args
  Some l => match siteRefOf l
    Some _ => (tagInt e (siteOperand e (siteImm e l)), LTInt)
    None => emitLit e (LInt (sitePacked e l))
  None => gapE e "a trap-site literal takes a file and four range coordinates"

-- `call void @<fn>(<args>)` on i64 words, or its `_at` twin with the packed
-- [site] appended when the site is located.
export
emitTrapCall : Emit -> String -> List String -> String -> Unit
emitTrapCall e fn args site
  | site == "0" = emit e (rtLine e "" "void" fn (i64Ops args))
  | otherwise = emitSiteTrapCall e fn args site

-- The `_at` twin call, whether or not the site is located (site 0 is unlocated).
emitSiteTrapCall : Emit -> String -> List String -> String -> Unit
emitSiteTrapCall e fn args site = match siteTrapDecl fn
  None => gapU e ("unknown located trap: " ++ fn)
  Some decl =>
    if contains fn !e.siteTraps then
      ()
    else
      registerL
        e
        (declareSymbol
          (Foreign (fn ++ "_at"))
          (runtimePrototype decl)
          !e.symOrigin)
      e.siteTraps := fn :: !e.siteTraps
    let operand = siteOperand e site
    emit e (rtLine e "" "void" (fn ++ "_at") (i64Ops (args ++ [operand])))

-- The `declare` of each `_at` twin the program calls.  They go ahead of the
-- preamble, so every partition sees them.
export
siteTrapDeclares : Emit -> List String
siteTrapDeclares e =
  map
    (fn => match siteTrapDecl fn
      Some decl =>
        "declare " ++ prototypeText (fn ++ "_at") (runtimePrototype decl)
      None => gapStr e ("unknown located trap: " ++ fn))
    (reverseL !e.siteTraps)

-- The site file table, the runtime's `struct mdk_site_file_table` with one row
-- per file sorted by id, behind the `mdk_binary_sites` pointer the runtime reads
-- (a weak null there when a program defines none). The prelude half never
-- defines a table, and neither does a library package: its interface supplies
-- the additional paths for each linked bytecode object. Keep writable linkage
-- for bytecode hosts that install a table of their own.
export
siteFileTable : Emit -> List String
siteFileTable e =
  match if libraryHalf e.input then [] else (identityOf e).orderedFiles
    [] => []
    files =>
      let n = intToString (listLen files)
      -- the entry's unit does not see whether another unit loads objects
      let linkage =
        if !e.loadsObjects || unitMode e.input then "global" else "constant"
      let rowsTy = "[\{n} x { i32, ptr, i32 }]"
      let tableTy = "{ i32, ptr, ptr, i32, ptr }"
      registerGlobal e False ".siterows" rowsTy
      registerGlobal e False ".sitetable" tableTy
      registerGlobal e False "mdk_binary_sites" "ptr"
      let strings = siteFileStrings e 0 files
      ["; mdk-module \{scopeProgram}"]
        ++ map fst strings
        ++ [
          "@.siterows = private unnamed_addr constant \{rowsTy} [\{joinWith ", " (map snd strings)}]",
          "@.sitetable = private unnamed_addr constant \{tableTy} { i32 \{n}, ptr @.siterows, ptr null, i32 0, ptr null }",
          "@mdk_binary_sites = \{linkage} ptr @.sitetable",
        ]

-- each file's path constant, from the [i]th, with the row naming it.
siteFileStrings : Emit -> Int -> List (Int, String) -> List (String, String)
siteFileStrings _ _ [] = []
siteFileStrings e i ((id, f) :: rest) =
  let sym = ".sitef.\{intToString i}"
  let (size, ty, constant) = cStringParts f
  registerGlobal e False sym ty
  let row =
    "{ i32, ptr, i32 } { i32 \{intToString id}, ptr @\{sym}, i32 \{intToString size} }"
  ("@\{sym} = \{constant}", row) :: siteFileStrings e (i + 1) rest

-- A decision tree's miss: the abort its site names, then `unreachable`.
export
emitFailTrap : Emit -> FailSite -> Unit
emitFailTrap e (NoArm l) =
  emitTrapCall e "mdk_nonexhaustive_match" [] (siteImm e l)
  emit e "  unreachable"
emitFailTrap e (LetRefuted l) =
  emitTrapCall e "mdk_let_refute" [] (siteImm e l)
  emit e "  unreachable"
emitFailTrap e (VariantMiss l con) =
  let (name, _) = emitLit e (LString con)
  emitSiteTrapCall e "mdk_variant_update_miss" [name] (siteImm e l)
  emit e "  unreachable"

-- Only a linked package can synchronously call a bytecode closure.
export
packageCallSite : Emit -> CExpr -> String
packageCallSite e app =
  if packageMode e.input then siteImm e (appSourceLoc app) else "0"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "ftLabelOf" false) (mem "labelFallthrough" false) (mem "appSourceLoc" false) (mem "siteLiteralLocOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "tagInt" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitLit" false) (mem "cStringParts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapU" false) (mem "gapStr" false) (mem "Emit" false) (mem "identityOf" false) (mem "emitHalfPrelude" false) (mem "packageMode" false) (mem "libraryHalf" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeProgram" false) (mem "freshReg" false) (mem "emit" false) (mem "registerL" false) (mem "sharedLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "runtimePrototype" false) (mem "siteTrapDecl" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" true) (mem "declareSymbol" false) (mem "prototypeText" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "packageRangeToken" false) (mem "packSite" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "FailSite" true) (mem "siteRefOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "listLen" false) (mem "contains" false) (mem "startsWith" false) (mem "joinWith" false) (mem "splitOnChar" false))))
(DTypeSig true "emitFallthrough" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitFallthrough" ((PVar "e") (PVar "fname")) (EMatch (EApp (EVar "ftLabelOf") (EVar "fname")) (arm (PCon "Some" (PVar "lbl")) () (EBlock (DoLet false false PWild (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "lbl")) (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_nonexhaustive_match"))) (EListLit)) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "lbl"))) (EVar "lbl"))) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "lbl"))))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTInt"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_nonexhaustive_match"))) (EListLit)))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTInt")))))))
(DTypeSig true "siteFtLabel" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyCon "String"))))
(DFunDef false "siteFtLabel" ((PVar "e") (PVar "site")) (EBlock (DoLet false false (PVar "imm") (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "site"))) (DoExpr (EIf (EBinOp "==" (EVar "imm") (ELit (LString "0"))) (ELit (LString "")) (EBinOp "++" (ELit (LString "@")) (EVar "imm"))))))
(DTypeSig true "siteFtBody" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "siteFtBody" ((PVar "e") (PVar "site") (PVar "body")) (EMatch (EApp (EApp (EVar "siteFtLabel") (EVar "e")) (EVar "site")) (arm (PLit (LString "")) () (EVar "body")) (arm (PVar "lbl") () (EApp (EApp (EVar "labelFallthrough") (EVar "body")) (EVar "lbl")))))
(DTypeSig true "siteImm" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyCon "String"))))
(DFunDef false "siteImm" ((PVar "e") (PVar "l")) (EMatch (EApp (EVar "siteRefOf") (EVar "l")) (arm (PCon "Some" (PTuple (PVar "table") (PVar "index"))) () (EBlock (DoLet false false (PVar "symbol") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSiteTable") (EVar "table")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "siteRefs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "symbol")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "siteRefs"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siteRefMark"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "index")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "")))))) (arm (PCon "None") () (EApp (EVar "intToString") (EApp (EApp (EVar "sitePacked") (EVar "e")) (EVar "l"))))))
(DTypeSig false "siteRefMark" (TyCon "String"))
(DFunDef false "siteRefMark" () (ELit (LString "ref ")))
(DTypeSig true "siteOperand" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "siteOperand" ((PVar "e") (PVar "site")) (EIf (EApp (EApp (EVar "startsWith") (EVar "siteRefMark")) (EVar "site")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "site")) (arm (PList PWild (PVar "index") (PVar "symbol")) () (EBlock (DoLet false false (PVar "reg") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "reg"))) (ELit (LString " = load i64, ptr getelementptr inbounds (i64, ptr @"))) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "index"))) (ELit (LString ")"))))) (DoExpr (EVar "reg")))) (arm PWild () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (ELit (LString "malformed site reference: ")) (EVar "site"))))) (EVar "site")))
(DTypeSig true "siteTableLines" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteTableLines" ((PVar "e")) (EMatch (EFieldAccess (EFieldAccess (EVar "e") "input") "unitInput") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "unit")) () (EBlock (DoLet false false (PVar "linkage") (EApp (EApp (EVar "sharedLinkage") (EVar "e")) (ELit (LString "constant")))) (DoLet false false (PVar "own") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "table") (PVar "sites"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSiteTable") (EVar "table")))) (DoLet false false (PVar "words") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "i64 ")) (EApp (EVar "intToString") (EApp (EApp (EVar "sitePacked") (EVar "e")) (EVar "l")))))) (EVar "sites"))) (DoExpr (ETuple (EVar "symbol") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "sites"))))) (ELit (LString " x i64] ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "words")))) (ELit (LString "]")))))))) (EFieldAccess (EVar "unit") "unitSites"))) (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "own")) (EApp (EApp (EVar "map") (ELam ((PVar "symbol")) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " = external constant [0 x i64]"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "symbol")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "symbol")) (EVar "defined"))))) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "e") "siteRefs")))))))))))
(DTypeSig false "sitePacked" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "sitePacked" ((PVar "e") (PVar "loc")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "packSite") (EApp (EVar "identityOf") (EVar "e"))) (EVar "loc"))) (DoExpr (EMatch (EFieldAccess (EVar "e") "packageSites") (arm (PCon "None") () (EVar "start")) (arm (PCon "Some" (PVar "sites")) () (EApp (EApp (EApp (EVar "packageRangeToken") (EVar "sites")) (EVar "start")) (EVar "loc"))))))))
(DTypeSig true "emitSiteLiteral" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitSiteLiteral" ((PVar "e") (PVar "args")) (EMatch (EApp (EVar "siteLiteralLocOf") (EVar "args")) (arm (PCon "Some" (PVar "l")) () (EMatch (EApp (EVar "siteRefOf") (EVar "l")) (arm (PCon "Some" PWild) () (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EApp (EVar "siteOperand") (EVar "e")) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (EVar "LTInt"))) (arm (PCon "None") () (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EApp (EApp (EVar "sitePacked") (EVar "e")) (EVar "l"))))))) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "a trap-site literal takes a file and four range coordinates"))))))
(DTypeSig true "emitTrapCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitTrapCall" ((PVar "e") (PVar "fn") (PVar "args") (PVar "site")) (EIf (EBinOp "==" (EVar "site") (ELit (LString "0"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EVar "fn")) (EApp (EVar "i64Ops") (EVar "args")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "emitSiteTrapCall") (EVar "e")) (EVar "fn")) (EVar "args")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitSiteTrapCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitSiteTrapCall" ((PVar "e") (PVar "fn") (PVar "args") (PVar "site")) (EMatch (EApp (EVar "siteTrapDecl") (EVar "fn")) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (ELit (LString "unknown located trap: ")) (EVar "fn")))) (arm (PCon "Some" (PVar "decl")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EUnOp "!" (EFieldAccess (EVar "e") "siteTraps"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EBinOp "++" (EVar "fn") (ELit (LString "_at"))))) (EApp (EVar "runtimePrototype") (EVar "decl"))) (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "siteTraps")) (EBinOp "::" (EVar "fn") (EUnOp "!" (EFieldAccess (EVar "e") "siteTraps")))))))) (DoLet false false (PVar "operand") (EApp (EApp (EVar "siteOperand") (EVar "e")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EBinOp "++" (EVar "fn") (ELit (LString "_at")))) (EApp (EVar "i64Ops") (EBinOp "++" (EVar "args") (EListLit (EVar "operand")))))))))))
(DTypeSig true "siteTrapDeclares" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteTrapDeclares" ((PVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "fn")) (EMatch (EApp (EVar "siteTrapDecl") (EVar "fn")) (arm (PCon "Some" (PVar "decl")) () (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EBinOp "++" (EVar "fn") (ELit (LString "_at")))) (EApp (EVar "runtimePrototype") (EVar "decl"))))) (arm (PCon "None") () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (ELit (LString "unknown located trap: ")) (EVar "fn"))))))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "siteTraps")))))
(DTypeSig true "siteFileTable" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteFileTable" ((PVar "e")) (EMatch (EIf (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input")) (EListLit) (EFieldAccess (EApp (EVar "identityOf") (EVar "e")) "orderedFiles")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "files")))) (DoLet false false (PVar "linkage") (EIf (EBinOp "||" (EUnOp "!" (EFieldAccess (EVar "e") "loadsObjects")) (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input"))) (ELit (LString "global")) (ELit (LString "constant")))) (DoLet false false (PVar "rowsTy") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " x { i32, ptr, i32 }]")))) (DoLet false false (PVar "tableTy") (ELit (LString "{ i32, ptr, ptr, i32, ptr }"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString ".siterows"))) (EVar "rowsTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString ".sitetable"))) (EVar "tableTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_binary_sites"))) (ELit (LString "ptr")))) (DoLet false false (PVar "strings") (EApp (EApp (EApp (EVar "siteFileStrings") (EVar "e")) (ELit (LInt 0))) (EVar "files"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-module ")) (EApp (EVar "$core.display") (EVar "scopeProgram"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "strings"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@.siterows = private unnamed_addr constant ")) (EApp (EVar "$core.display") (EVar "rowsTy"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "strings"))))) (ELit (LString "]"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@.sitetable = private unnamed_addr constant ")) (EApp (EVar "$core.display") (EVar "tableTy"))) (ELit (LString " { i32 "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", ptr @.siterows, ptr null, i32 0, ptr null }"))) (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_binary_sites = ")) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " ptr @.sitetable"))))))))))
(DTypeSig false "siteFileStrings" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "siteFileStrings" (PWild PWild (PList)) (EListLit))
(DFunDef false "siteFileStrings" ((PVar "e") (PVar "i") (PCons (PTuple (PVar "id") (PVar "f")) (PVar "rest"))) (EBlock (DoLet false false (PVar "sym") (EBinOp "++" (EBinOp "++" (ELit (LString ".sitef.")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "size") (PVar "ty") (PVar "constant")) (EApp (EVar "cStringParts") (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoLet false false (PVar "row") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ i32, ptr, i32 } { i32 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString " }")))) (DoExpr (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "constant"))) (ELit (LString ""))) (EVar "row")) (EApp (EApp (EApp (EVar "siteFileStrings") (EVar "e")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig true "emitFailTrap" (TyFun (TyCon "Emit") (TyFun (TyCon "FailSite") (TyCon "Unit"))))
(DFunDef false "emitFailTrap" ((PVar "e") (PCon "NoArm" (PVar "l"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_nonexhaustive_match"))) (EListLit)) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitFailTrap" ((PVar "e") (PCon "LetRefuted" (PVar "l"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_let_refute"))) (EListLit)) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitFailTrap" ((PVar "e") (PCon "VariantMiss" (PVar "l") (PVar "con"))) (EBlock (DoLet false false (PTuple (PVar "name") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EVar "con")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitSiteTrapCall") (EVar "e")) (ELit (LString "mdk_variant_update_miss"))) (EListLit (EVar "name"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DTypeSig true "packageCallSite" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "String"))))
(DFunDef false "packageCallSite" ((PVar "e") (PVar "app")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "siteImm") (EVar "e")) (EApp (EVar "appSourceLoc") (EVar "app"))) (ELit (LString "0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "ftLabelOf" false) (mem "labelFallthrough" false) (mem "appSourceLoc" false) (mem "siteLiteralLocOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "tagInt" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitLit" false) (mem "cStringParts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapU" false) (mem "gapStr" false) (mem "Emit" false) (mem "identityOf" false) (mem "emitHalfPrelude" false) (mem "packageMode" false) (mem "libraryHalf" false) (mem "unitMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeProgram" false) (mem "freshReg" false) (mem "emit" false) (mem "registerL" false) (mem "sharedLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "runtimePrototype" false) (mem "siteTrapDecl" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" true) (mem "declareSymbol" false) (mem "prototypeText" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "packageRangeToken" false) (mem "packSite" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "FailSite" true) (mem "siteRefOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "listLen" false) (mem "contains" false) (mem "startsWith" false) (mem "joinWith" false) (mem "splitOnChar" false))))
(DTypeSig true "emitFallthrough" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitFallthrough" ((PVar "e") (PVar "fname")) (EMatch (EApp (EVar "ftLabelOf") (EVar "fname")) (arm (PCon "Some" (PVar "lbl")) () (EBlock (DoLet false false PWild (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "lbl")) (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_nonexhaustive_match"))) (EListLit)) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "lbl"))) (EVar "lbl"))) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "lbl"))))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTInt"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_nonexhaustive_match"))) (EListLit)))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTInt")))))))
(DTypeSig true "siteFtLabel" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyCon "String"))))
(DFunDef false "siteFtLabel" ((PVar "e") (PVar "site")) (EBlock (DoLet false false (PVar "imm") (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "site"))) (DoExpr (EIf (EBinOp "==" (EVar "imm") (ELit (LString "0"))) (ELit (LString "")) (EBinOp "++" (ELit (LString "@")) (EVar "imm"))))))
(DTypeSig true "siteFtBody" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "siteFtBody" ((PVar "e") (PVar "site") (PVar "body")) (EMatch (EApp (EApp (EVar "siteFtLabel") (EVar "e")) (EVar "site")) (arm (PLit (LString "")) () (EVar "body")) (arm (PVar "lbl") () (EApp (EApp (EVar "labelFallthrough") (EVar "body")) (EVar "lbl")))))
(DTypeSig true "siteImm" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyCon "String"))))
(DFunDef false "siteImm" ((PVar "e") (PVar "l")) (EMatch (EApp (EVar "siteRefOf") (EVar "l")) (arm (PCon "Some" (PTuple (PVar "table") (PVar "index"))) () (EBlock (DoLet false false (PVar "symbol") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSiteTable") (EVar "table")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "siteRefs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "symbol")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "siteRefs"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siteRefMark"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EMethodRef "index")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "")))))) (arm (PCon "None") () (EApp (EVar "intToString") (EApp (EApp (EVar "sitePacked") (EVar "e")) (EVar "l"))))))
(DTypeSig false "siteRefMark" (TyCon "String"))
(DFunDef false "siteRefMark" () (ELit (LString "ref ")))
(DTypeSig true "siteOperand" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "siteOperand" ((PVar "e") (PVar "site")) (EIf (EApp (EApp (EVar "startsWith") (EVar "siteRefMark")) (EVar "site")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "site")) (arm (PList PWild (PVar "index") (PVar "symbol")) () (EBlock (DoLet false false (PVar "reg") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "reg"))) (ELit (LString " = load i64, ptr getelementptr inbounds (i64, ptr @"))) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EMethodRef "index"))) (ELit (LString ")"))))) (DoExpr (EVar "reg")))) (arm PWild () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (ELit (LString "malformed site reference: ")) (EVar "site"))))) (EVar "site")))
(DTypeSig true "siteTableLines" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteTableLines" ((PVar "e")) (EMatch (EFieldAccess (EFieldAccess (EVar "e") "input") "unitInput") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "unit")) () (EBlock (DoLet false false (PVar "linkage") (EApp (EApp (EVar "sharedLinkage") (EVar "e")) (ELit (LString "constant")))) (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "table") (PVar "sites"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSiteTable") (EVar "table")))) (DoLet false false (PVar "words") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "i64 ")) (EApp (EVar "intToString") (EApp (EApp (EVar "sitePacked") (EVar "e")) (EVar "l")))))) (EVar "sites"))) (DoExpr (ETuple (EVar "symbol") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "sites"))))) (ELit (LString " x i64] ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "words")))) (ELit (LString "]")))))))) (EFieldAccess (EVar "unit") "unitSites"))) (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "own")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "symbol")) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString " = external constant [0 x i64]"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "symbol")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "symbol")) (EVar "defined"))))) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "e") "siteRefs")))))))))))
(DTypeSig false "sitePacked" (TyFun (TyCon "Emit") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "sitePacked" ((PVar "e") (PVar "loc")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "packSite") (EApp (EVar "identityOf") (EVar "e"))) (EVar "loc"))) (DoExpr (EMatch (EFieldAccess (EVar "e") "packageSites") (arm (PCon "None") () (EVar "start")) (arm (PCon "Some" (PVar "sites")) () (EApp (EApp (EApp (EVar "packageRangeToken") (EVar "sites")) (EVar "start")) (EVar "loc"))))))))
(DTypeSig true "emitSiteLiteral" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitSiteLiteral" ((PVar "e") (PVar "args")) (EMatch (EApp (EVar "siteLiteralLocOf") (EVar "args")) (arm (PCon "Some" (PVar "l")) () (EMatch (EApp (EVar "siteRefOf") (EVar "l")) (arm (PCon "Some" PWild) () (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EApp (EVar "siteOperand") (EVar "e")) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (EVar "LTInt"))) (arm (PCon "None") () (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EApp (EApp (EVar "sitePacked") (EVar "e")) (EVar "l"))))))) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "a trap-site literal takes a file and four range coordinates"))))))
(DTypeSig true "emitTrapCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitTrapCall" ((PVar "e") (PVar "fn") (PVar "args") (PVar "site")) (EIf (EBinOp "==" (EVar "site") (ELit (LString "0"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EVar "fn")) (EApp (EVar "i64Ops") (EVar "args")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "emitSiteTrapCall") (EVar "e")) (EVar "fn")) (EVar "args")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitSiteTrapCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitSiteTrapCall" ((PVar "e") (PVar "fn") (PVar "args") (PVar "site")) (EMatch (EApp (EVar "siteTrapDecl") (EVar "fn")) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (ELit (LString "unknown located trap: ")) (EVar "fn")))) (arm (PCon "Some" (PVar "decl")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EUnOp "!" (EFieldAccess (EVar "e") "siteTraps"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EBinOp "++" (EVar "fn") (ELit (LString "_at"))))) (EApp (EVar "runtimePrototype") (EVar "decl"))) (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "siteTraps")) (EBinOp "::" (EVar "fn") (EUnOp "!" (EFieldAccess (EVar "e") "siteTraps")))))))) (DoLet false false (PVar "operand") (EApp (EApp (EVar "siteOperand") (EVar "e")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EBinOp "++" (EVar "fn") (ELit (LString "_at")))) (EApp (EVar "i64Ops") (EBinOp "++" (EVar "args") (EListLit (EVar "operand")))))))))))
(DTypeSig true "siteTrapDeclares" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteTrapDeclares" ((PVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fn")) (EMatch (EApp (EVar "siteTrapDecl") (EVar "fn")) (arm (PCon "Some" (PVar "decl")) () (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EBinOp "++" (EVar "fn") (ELit (LString "_at")))) (EApp (EVar "runtimePrototype") (EVar "decl"))))) (arm (PCon "None") () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (ELit (LString "unknown located trap: ")) (EVar "fn"))))))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "siteTraps")))))
(DTypeSig true "siteFileTable" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteFileTable" ((PVar "e")) (EMatch (EIf (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input")) (EListLit) (EFieldAccess (EApp (EVar "identityOf") (EVar "e")) "orderedFiles")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "files")))) (DoLet false false (PVar "linkage") (EIf (EBinOp "||" (EUnOp "!" (EFieldAccess (EVar "e") "loadsObjects")) (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input"))) (ELit (LString "global")) (ELit (LString "constant")))) (DoLet false false (PVar "rowsTy") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " x { i32, ptr, i32 }]")))) (DoLet false false (PVar "tableTy") (ELit (LString "{ i32, ptr, ptr, i32, ptr }"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString ".siterows"))) (EVar "rowsTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString ".sitetable"))) (EVar "tableTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (ELit (LString "mdk_binary_sites"))) (ELit (LString "ptr")))) (DoLet false false (PVar "strings") (EApp (EApp (EApp (EVar "siteFileStrings") (EVar "e")) (ELit (LInt 0))) (EVar "files"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-module ")) (EApp (EVar "$core.display") (EVar "scopeProgram"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "strings"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@.siterows = private unnamed_addr constant ")) (EApp (EVar "$core.display") (EVar "rowsTy"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "strings"))))) (ELit (LString "]"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@.sitetable = private unnamed_addr constant ")) (EApp (EVar "$core.display") (EVar "tableTy"))) (ELit (LString " { i32 "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", ptr @.siterows, ptr null, i32 0, ptr null }"))) (EBinOp "++" (EBinOp "++" (ELit (LString "@mdk_binary_sites = ")) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " ptr @.sitetable"))))))))))
(DTypeSig false "siteFileStrings" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "siteFileStrings" (PWild PWild (PList)) (EListLit))
(DFunDef false "siteFileStrings" ((PVar "e") (PVar "i") (PCons (PTuple (PVar "id") (PVar "f")) (PVar "rest"))) (EBlock (DoLet false false (PVar "sym") (EBinOp "++" (EBinOp "++" (ELit (LString ".sitef.")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (DoLet false false (PTuple (PVar "size") (PVar "ty") (PVar "constant")) (EApp (EVar "cStringParts") (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoLet false false (PVar "row") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{ i32, ptr, i32 } { i32 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString ", i32 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString " }")))) (DoExpr (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "constant"))) (ELit (LString ""))) (EVar "row")) (EApp (EApp (EApp (EVar "siteFileStrings") (EVar "e")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig true "emitFailTrap" (TyFun (TyCon "Emit") (TyFun (TyCon "FailSite") (TyCon "Unit"))))
(DFunDef false "emitFailTrap" ((PVar "e") (PCon "NoArm" (PVar "l"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_nonexhaustive_match"))) (EListLit)) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitFailTrap" ((PVar "e") (PCon "LetRefuted" (PVar "l"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_let_refute"))) (EListLit)) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitFailTrap" ((PVar "e") (PCon "VariantMiss" (PVar "l") (PVar "con"))) (EBlock (DoLet false false (PTuple (PVar "name") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EVar "con")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitSiteTrapCall") (EVar "e")) (ELit (LString "mdk_variant_update_miss"))) (EListLit (EVar "name"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DTypeSig true "packageCallSite" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "String"))))
(DFunDef false "packageCallSite" ((PVar "e") (PVar "app")) (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "siteImm") (EVar "e")) (EApp (EVar "appSourceLoc") (EVar "app"))) (ELit (LString "0"))))
