# META
source_lines=100
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Route(..)}
import ir.core_ir.{
  CExpr(..),
  CImplBody(..),
  CImplEntry(..),
  CProgram(..),
  MethodEvidence(..),
  entryIface,
  entryIdentity,
  entryKey,
  entryMethod,
  entryParts,
  isGivenRooted,
  leadingDictParams,
}
import ir.core_walk.{rewriteProgram}
import list.{reverse}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omMapValues}
import support.util.{dedupBy}
-- Core IR devirtualization of a method with one implementation, as GHC resolves
-- a class method whose instance is known.  A method occurrence whose evidence is a
-- runtime dictionary (a given, a forwarded given or a projection out of one)
-- names the instance directly when its interface has exactly one entry for the
-- method at the occurrence's arity and that entry takes no leading dictionary
-- parameter: every well-typed call reaches that entry, whatever the dictionary
-- holds.
--
-- The call is then a direct call of that entry on both backends, and Wasm
-- loses its slot load.  An inherited default always receives its instance as a
-- leading dictionary parameter, so it never qualifies.
--
-- The count is over the program given.  A program that is only part of the final
-- one (a prelude lowered alone) can show one entry where the whole has two, so
-- the caller runs this pass on whole programs only.

-- Every occurrence of [prog] that qualifies names its sole entry's instance key.
-- [declared] is every entry of the program as declared: an interface keeps its
-- dictionaries when a reach pass left one of its instances in [prog], so a call's
-- shape does not depend on which other instances a program happens to use.
export
directSoleImpl : List CImplEntry -> CProgram -> CProgram
directSoleImpl declared (prog@(CProgram _ _ _ impls _ _)) =
  rewriteProgram
    (devirtSite (entriesByMethod declared) (entriesByMethod impls))
    prog

devirtSite : OrdMap (List CImplEntry) ->
  OrdMap (List CImplEntry) ->
  CExpr ->
  CExpr
devirtSite declared kept (CMethod name ev)
  | isGivenRooted ev.meDispatch
    && isSome (soleEntry declared name ev) = match soleEntry kept name ev
    Some key => CMethod name { ev | meDispatch = RKey key [] [] }
    None => CMethod name ev
devirtSite _ _ e = e

-- The instance key of the one entry [ev] can reach, when it needs nothing from a
-- dictionary.
soleEntry : OrdMap (List CImplEntry) ->
  String ->
  MethodEvidence ->
  Option String
soleEntry table name ev =
  match (narrowedEntries
    (optionOr [] (omLookup name table))
    ev.meIface
    ev.meArity)
    [ent] =>
      if leadingDictParams (fst (entryParts ent)) <= 0 then
        Some (entryKey ent)
      else
        None
    _ => None

-- The entries a site of interface [iface] (`""`: any) at [arity] can reach.
narrowedEntries : List CImplEntry -> String -> Int -> List CImplEntry
narrowedEntries entries iface arity =
  filter
    (ent => entryDeclaredArity ent == arity)
    (filter (ent => iface == "" || entryIface ent == iface) entries)

-- Each method's entries in program order, with literal duplicates (the same
-- tag, key and interface reached by more than one re-export) collapsed to their
-- last occurrence, as the emitters' own scan of a method's impls does.
entriesByMethod : List CImplEntry -> OrdMap (List CImplEntry)
entriesByMethod impls =
  let newestFirst =
    fold
      (acc ent =>
        omInsert
          (entryMethod ent)
          (ent :: optionOr [] (omLookup (entryMethod ent) acc))
          acc)
      omEmpty
      impls
  omMapValues (rev => reverse (dedupBy entryIdentity rev)) newestFirst

entryDeclaredArity : CImplEntry -> Int
entryDeclaredArity (CImplEntry _ _ declared _) = declared
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "MethodEvidence" true) (mem "entryIface" false) (mem "entryIdentity" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "isGivenRooted" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedupBy" false))))
(DTypeSig true "directSoleImpl" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "directSoleImpl" ((PVar "declared") (PAs "prog" (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild PWild))) (EApp (EApp (EVar "rewriteProgram") (EApp (EApp (EVar "devirtSite") (EApp (EVar "entriesByMethod") (EVar "declared"))) (EApp (EVar "entriesByMethod") (EVar "impls")))) (EVar "prog")))
(DTypeSig false "devirtSite" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "devirtSite" ((PVar "declared") (PVar "kept") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EIf (EBinOp "&&" (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "soleEntry") (EVar "declared")) (EVar "name")) (EVar "ev")))) (EMatch (EApp (EApp (EApp (EVar "soleEntry") (EVar "kept")) (EVar "name")) (EVar "ev")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "CMethod") (EVar "name")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EApp (EApp (EApp (EVar "RKey") (EVar "key")) (EListLit)) (EListLit))))))) (arm (PCon "None") () (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "devirtSite" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "soleEntry" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "soleEntry" ((PVar "table") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EApp (EVar "narrowedEntries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))) (EFieldAccess (EVar "ev") "meIface")) (EFieldAccess (EVar "ev") "meArity")) (arm (PList (PVar "ent")) () (EIf (EBinOp "<=" (EApp (EVar "leadingDictParams") (EApp (EVar "fst") (EApp (EVar "entryParts") (EVar "ent")))) (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EVar "entryKey") (EVar "ent"))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "narrowedEntries" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "narrowedEntries" ((PVar "entries") (PVar "iface") (PVar "arity")) (EApp (EApp (EVar "filter") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "entryDeclaredArity") (EVar "ent")) (EVar "arity")))) (EApp (EApp (EVar "filter") (ELam ((PVar "ent")) (EBinOp "||" (EBinOp "==" (EVar "iface") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "entryIface") (EVar "ent")) (EVar "iface"))))) (EVar "entries"))))
(DTypeSig false "entriesByMethod" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "entriesByMethod" ((PVar "impls")) (EBlock (DoLet false false (PVar "newestFirst") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ent")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "entryMethod") (EVar "ent"))) (EBinOp "::" (EVar "ent") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "entryMethod") (EVar "ent"))) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EVar "omMapValues") (ELam ((PVar "rev")) (EApp (EVar "reverse") (EApp (EApp (EVar "dedupBy") (EVar "entryIdentity")) (EVar "rev"))))) (EVar "newestFirst")))))
(DTypeSig false "entryDeclaredArity" (TyFun (TyCon "CImplEntry") (TyCon "Int")))
(DFunDef false "entryDeclaredArity" ((PCon "CImplEntry" PWild PWild (PVar "declared") PWild)) (EVar "declared"))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "MethodEvidence" true) (mem "entryIface" false) (mem "entryIdentity" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "isGivenRooted" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedupBy" false))))
(DTypeSig true "directSoleImpl" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "directSoleImpl" ((PVar "declared") (PAs "prog" (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild PWild))) (EApp (EApp (EVar "rewriteProgram") (EApp (EApp (EVar "devirtSite") (EApp (EVar "entriesByMethod") (EVar "declared"))) (EApp (EVar "entriesByMethod") (EVar "impls")))) (EVar "prog")))
(DTypeSig false "devirtSite" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "devirtSite" ((PVar "declared") (PVar "kept") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EIf (EBinOp "&&" (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "soleEntry") (EVar "declared")) (EVar "name")) (EVar "ev")))) (EMatch (EApp (EApp (EApp (EVar "soleEntry") (EVar "kept")) (EVar "name")) (EVar "ev")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "CMethod") (EVar "name")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EApp (EApp (EApp (EVar "RKey") (EVar "key")) (EListLit)) (EListLit))))))) (arm (PCon "None") () (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "devirtSite" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "soleEntry" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "soleEntry" ((PVar "table") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EApp (EVar "narrowedEntries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))) (EFieldAccess (EVar "ev") "meIface")) (EFieldAccess (EVar "ev") "meArity")) (arm (PList (PVar "ent")) () (EIf (EBinOp "<=" (EApp (EVar "leadingDictParams") (EApp (EVar "fst") (EApp (EVar "entryParts") (EVar "ent")))) (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EVar "entryKey") (EVar "ent"))) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "narrowedEntries" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "narrowedEntries" ((PVar "entries") (PVar "iface") (PVar "arity")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "entryDeclaredArity") (EVar "ent")) (EVar "arity")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "ent")) (EBinOp "||" (EBinOp "==" (EVar "iface") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "entryIface") (EVar "ent")) (EVar "iface"))))) (EVar "entries"))))
(DTypeSig false "entriesByMethod" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "entriesByMethod" ((PVar "impls")) (EBlock (DoLet false false (PVar "newestFirst") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ent")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "entryMethod") (EVar "ent"))) (EBinOp "::" (EVar "ent") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "entryMethod") (EVar "ent"))) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EVar "omMapValues") (ELam ((PVar "rev")) (EApp (EVar "reverse") (EApp (EApp (EVar "dedupBy") (EVar "entryIdentity")) (EVar "rev"))))) (EVar "newestFirst")))))
(DTypeSig false "entryDeclaredArity" (TyFun (TyCon "CImplEntry") (TyCon "Int")))
(DFunDef false "entryDeclaredArity" ((PCon "CImplEntry" PWild PWild (PVar "declared") PWild)) (EVar "declared"))
