# META
source_lines=116
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_signature.mdk — declared signatures as lint rules compare
-- them: which type a file's top-level name declares, and whether two declared
-- types are the same up to the names of their variables.

import frontend.ast.{
  Ty(..),
  EffAtomTy(..),
  Constraint(..),
  Decl(..),
  authTermsSurface,
  binderDomainSurface,
  effAtomSurface,
  qualifierSource,
}
import hash_map.{HashMap, fromList}
import support.util.{dedup, escStr, joinWith, reverseL, sortUniqS}
import tools.lint_shared.{tyVarsOf}

-- name → the `Ty` its top-level `DTypeSig` declares.  Built by walking the
-- reversed decl list with an unconditional `insertInPlace`, so the FIRST
-- signature in the file wins (a file with two signatures for one name is already a resolve error;
-- this only fixes which one lint reads).
export
sigTyMapOf : List Decl -> HashMap String Ty
sigTyMapOf prog = fromList (reverseL (flatMap topSigPairL prog))

-- The name a declaration signs, with its type.
export
topSigPairL : Decl -> List (String, Ty)
topSigPairL (DTypeSig _ name ty _) = [(name, ty)]
topSigPairL (DAttrib _ d) = topSigPairL d
topSigPairL _ = []

-- ── declared-signature identity, up to renaming ───────────────────────────────
-- `tyCanon` renders a declared `Ty` to a canonical string in which every type
-- variable and every effect-ROW variable is replaced by its FIRST-OCCURRENCE
-- index.  So `List a -> List a` and `List xs -> List xs` share one string while
-- `List a -> List b` does not, and string equality on the result IS alpha-
-- equivalence of the two declarations.
--
-- Two normalizations beyond renaming, both because the written form is not the
-- meaning: an effect ROW is a SET, so its atoms are sorted and deduped, and a
-- CONSTRAINT list likewise.  Everything else — argument order, application
-- spine shape, tuple arity — is structural and preserved exactly.
--
-- This is a canonicaliser, NOT a printer: its output is never shown to anyone,
-- so it is free to be unambiguous rather than pretty.  Every constructor gets
-- its own bracketed head so no two distinct shapes can render to one string —
-- do not "simplify" it into something that reads like source, which is exactly
-- how a canonical form starts answering `a -> b` and `a b` the same way.
export
tyCanon : Ty -> String
tyCanon t = tyCanonIn (dedup (tyVarsOf t)) (dedup (rowVarsOf t)) t

-- effect-ROW variables (a row TAIL, `<Stdout | e>`), a namespace of their own:
-- an `e` here and an `e` in type position are different binders, so they get
-- different counters and can never be confused by the renaming.
rowVarsOf : Ty -> List String
rowVarsOf (TyVar _) = []
rowVarsOf (TyCon { tyConName = _ }) = []
rowVarsOf (TyApp f x) = rowVarsOf f ++ rowVarsOf x
rowVarsOf (TyFun a b) = rowVarsOf a ++ rowVarsOf b
rowVarsOf (TyTuple ts) = flatMap rowVarsOf ts
rowVarsOf (TyEffect _ tl t) = tl ++ rowVarsOf t
rowVarsOf (TyConstrained cs t) = flatMap constrRowVars cs ++ rowVarsOf t
rowVarsOf (TyRow _ tl _) = tl
rowVarsOf (TyAuth _ _) = []
rowVarsOf (TyNamed _ t _) = rowVarsOf t
rowVarsOf (TyQual t _ _) = rowVarsOf t

constrRowVars : Constraint -> List String
constrRowVars (Constraint { constraintArgs = args }) = flatMap rowVarsOf args

tyCanonIn : List String -> List String -> Ty -> String
tyCanonIn tvs rvs x0 = go x0
  where
    go (TyVar v) = "%t" ++ intToString (indexIn v tvs)
    go (TyCon { tyConName = n }) = "#" ++ n
    go (TyApp f x) = "(@ \{go f} \{go x})"
    go (TyFun a b) = "(-> \{go a} \{go b})"
    go (TyTuple ts) = "(, \{joinWith " " (map (tyCanonIn tvs rvs) ts)})"
    go (TyEffect es tl t) = "(eff \{rowCanon rvs es tl} \{go t})"
    go (TyRow es tl _) = "(row " ++ rowCanon rvs es tl ++ ")"
    go (TyAuth ps _) = "(auth " ++ authTermsSurface escStr ps ++ ")"
    -- An authority binder and a qualifier are part of what a declared type
    -- means: two signatures differing only in them are different signatures.
    go (TyNamed n t d) = "(named \{n} \{go t}\{binderDomainSurface d})"
    go (TyQual t ns _) = "(qual \{go t} \{qualifierSource escStr ns})"
    go (TyConstrained cs t) =
      "(=> \{joinWith " " (sortUniqS (map (constrCanon tvs rvs) cs))} \{go t})"

constrCanon : List String -> List String -> Constraint -> String
constrCanon tvs rvs (Constraint { constraintHead = h, constraintArgs = args }) =
  "[\{h} \{joinWith " " (map (tyCanonIn tvs rvs) args)}]"

rowCanon : List String -> List EffAtomTy -> List String -> String
rowCanon rvs es tl =
  "{\{joinWith " " (sortUniqS (map rowAtomCanon es))}\{rowTailCanon rvs tl}}"

rowAtomCanon : EffAtomTy -> String
rowAtomCanon a = effAtomSurface escStr a

rowTailCanon : List String -> List String -> String
rowTailCanon rvs tls =
  joinWith "" (map (v => " |%r" ++ intToString (indexIn v rvs)) tls)

-- position of `x` in `xs`, or -1 when absent — unreachable, since the order
-- lists are collected from the very type being rendered.
indexIn : String -> List String -> Int
indexIn x xs = indexInGo x xs 0

indexInGo : String -> List String -> Int -> Int
indexInGo _ [] _ = -1
indexInGo x (y :: ys) i
  | x == y = i
  | otherwise = indexInGo x ys (i + 1)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "EffAtomTy" true) (mem "Constraint" true) (mem "Decl" true) (mem "authTermsSurface" false) (mem "binderDomainSurface" false) (mem "effAtomSurface" false) (mem "qualifierSource" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "fromList" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "escStr" false) (mem "joinWith" false) (mem "reverseL" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "tyVarsOf" false))))
(DTypeSig true "sigTyMapOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "sigTyMapOf" ((PVar "prog")) (EApp (EVar "fromList") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (EVar "topSigPairL")) (EVar "prog")))))
(DTypeSig true "topSigPairL" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "topSigPairL" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild)) (EListLit (ETuple (EVar "name") (EVar "ty"))))
(DFunDef false "topSigPairL" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topSigPairL") (EVar "d")))
(DFunDef false "topSigPairL" (PWild) (EListLit))
(DTypeSig true "tyCanon" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "tyCanon" ((PVar "t")) (EApp (EApp (EApp (EVar "tyCanonIn") (EApp (EVar "dedup") (EApp (EVar "tyVarsOf") (EVar "t")))) (EApp (EVar "dedup") (EApp (EVar "rowVarsOf") (EVar "t")))) (EVar "t")))
(DTypeSig false "rowVarsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rowVarsOf" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "rowVarsOf" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "rowVarsOf" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "rowVarsOf") (EVar "f")) (EApp (EVar "rowVarsOf") (EVar "x"))))
(DFunDef false "rowVarsOf" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "rowVarsOf") (EVar "a")) (EApp (EVar "rowVarsOf") (EVar "b"))))
(DFunDef false "rowVarsOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "rowVarsOf")) (EVar "ts")))
(DFunDef false "rowVarsOf" ((PCon "TyEffect" PWild (PVar "tl") (PVar "t"))) (EBinOp "++" (EVar "tl") (EApp (EVar "rowVarsOf") (EVar "t"))))
(DFunDef false "rowVarsOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "constrRowVars")) (EVar "cs")) (EApp (EVar "rowVarsOf") (EVar "t"))))
(DFunDef false "rowVarsOf" ((PCon "TyRow" PWild (PVar "tl") PWild)) (EVar "tl"))
(DFunDef false "rowVarsOf" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "rowVarsOf" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "rowVarsOf") (EVar "t")))
(DFunDef false "rowVarsOf" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "rowVarsOf") (EVar "t")))
(DTypeSig false "constrRowVars" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrRowVars" ((PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "flatMap") (EVar "rowVarsOf")) (EVar "args")))
(DTypeSig false "tyCanonIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyCon "String")))))
(DFunDef false "tyCanonIn" ((PVar "tvs") (PVar "rvs") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyVar" (PVar "v"))) (EBinOp "++" (ELit (LString "%t")) (EApp (EVar "intToString") (EApp (EApp (EVar "indexIn") (EVar "v")) (EVar "tvs"))))) (clause ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EBinOp "++" (ELit (LString "#")) (EVar "n"))) (clause ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(@ ")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "x")))) (ELit (LString ")")))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(-> ")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "b")))) (ELit (LString ")")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "tyCanonIn") (EVar "tvs")) (EVar "rvs"))) (EVar "ts"))))) (ELit (LString ")")))) (clause ((PCon "TyEffect" (PVar "es") (PVar "tl") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(eff ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "rowCanon") (EVar "rvs")) (EVar "es")) (EVar "tl")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString ")")))) (clause ((PCon "TyRow" (PVar "es") (PVar "tl") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(row ")) (EApp (EApp (EApp (EVar "rowCanon") (EVar "rvs")) (EVar "es")) (EVar "tl"))) (ELit (LString ")")))) (clause ((PCon "TyAuth" (PVar "ps") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(auth ")) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "ps"))) (ELit (LString ")")))) (clause ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(named ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")")))) (clause ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(qual ")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ns")))) (ELit (LString ")")))) (clause ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(=> ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EApp (EApp (EVar "constrCanon") (EVar "tvs")) (EVar "rvs"))) (EVar "cs")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString ")")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "constrCanon" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyCon "String")))))
(DFunDef false "constrCanon" ((PVar "tvs") (PVar "rvs") (PRec "Constraint" ((rf "constraintHead" (PVar "h")) (rf "constraintArgs" (PVar "args"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "tyCanonIn") (EVar "tvs")) (EVar "rvs"))) (EVar "args"))))) (ELit (LString "]"))))
(DTypeSig false "rowCanon" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rowCanon" ((PVar "rvs") (PVar "es") (PVar "tl")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "rowAtomCanon")) (EVar "es")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "rowTailCanon") (EVar "rvs")) (EVar "tl")))) (ELit (LString "}"))))
(DTypeSig false "rowAtomCanon" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "rowAtomCanon" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig false "rowTailCanon" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "rowTailCanon" ((PVar "rvs") (PVar "tls")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (ELit (LString " |%r")) (EApp (EVar "intToString") (EApp (EApp (EVar "indexIn") (EVar "v")) (EVar "rvs")))))) (EVar "tls"))))
(DTypeSig false "indexIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "indexIn" ((PVar "x") (PVar "xs")) (EApp (EApp (EApp (EVar "indexInGo") (EVar "x")) (EVar "xs")) (ELit (LInt 0))))
(DTypeSig false "indexInGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "indexInGo" (PWild (PList) PWild) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "indexInGo" ((PVar "x") (PCons (PVar "y") (PVar "ys")) (PVar "i")) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "indexInGo") (EVar "x")) (EVar "ys")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "EffAtomTy" true) (mem "Constraint" true) (mem "Decl" true) (mem "authTermsSurface" false) (mem "binderDomainSurface" false) (mem "effAtomSurface" false) (mem "qualifierSource" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "fromList" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "escStr" false) (mem "joinWith" false) (mem "reverseL" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "tyVarsOf" false))))
(DTypeSig true "sigTyMapOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "sigTyMapOf" ((PVar "prog")) (EApp (EVar "fromList") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (EVar "topSigPairL")) (EVar "prog")))))
(DTypeSig true "topSigPairL" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "topSigPairL" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild)) (EListLit (ETuple (EVar "name") (EVar "ty"))))
(DFunDef false "topSigPairL" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topSigPairL") (EVar "d")))
(DFunDef false "topSigPairL" (PWild) (EListLit))
(DTypeSig true "tyCanon" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "tyCanon" ((PVar "t")) (EApp (EApp (EApp (EVar "tyCanonIn") (EApp (EVar "dedup") (EApp (EVar "tyVarsOf") (EVar "t")))) (EApp (EVar "dedup") (EApp (EVar "rowVarsOf") (EVar "t")))) (EVar "t")))
(DTypeSig false "rowVarsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rowVarsOf" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "rowVarsOf" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "rowVarsOf" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "rowVarsOf") (EVar "f")) (EApp (EVar "rowVarsOf") (EVar "x"))))
(DFunDef false "rowVarsOf" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "rowVarsOf") (EVar "a")) (EApp (EVar "rowVarsOf") (EVar "b"))))
(DFunDef false "rowVarsOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "rowVarsOf")) (EVar "ts")))
(DFunDef false "rowVarsOf" ((PCon "TyEffect" PWild (PVar "tl") (PVar "t"))) (EBinOp "++" (EVar "tl") (EApp (EVar "rowVarsOf") (EVar "t"))))
(DFunDef false "rowVarsOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "constrRowVars")) (EVar "cs")) (EApp (EVar "rowVarsOf") (EVar "t"))))
(DFunDef false "rowVarsOf" ((PCon "TyRow" PWild (PVar "tl") PWild)) (EVar "tl"))
(DFunDef false "rowVarsOf" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "rowVarsOf" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "rowVarsOf") (EVar "t")))
(DFunDef false "rowVarsOf" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "rowVarsOf") (EVar "t")))
(DTypeSig false "constrRowVars" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrRowVars" ((PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EDictApp "flatMap") (EVar "rowVarsOf")) (EVar "args")))
(DTypeSig false "tyCanonIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyCon "String")))))
(DFunDef false "tyCanonIn" ((PVar "tvs") (PVar "rvs") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyVar" (PVar "v"))) (EBinOp "++" (ELit (LString "%t")) (EApp (EVar "intToString") (EApp (EApp (EVar "indexIn") (EVar "v")) (EVar "tvs"))))) (clause ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EBinOp "++" (ELit (LString "#")) (EVar "n"))) (clause ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(@ ")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "x")))) (ELit (LString ")")))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(-> ")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "b")))) (ELit (LString ")")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "tyCanonIn") (EVar "tvs")) (EVar "rvs"))) (EVar "ts"))))) (ELit (LString ")")))) (clause ((PCon "TyEffect" (PVar "es") (PVar "tl") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(eff ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "rowCanon") (EVar "rvs")) (EVar "es")) (EVar "tl")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString ")")))) (clause ((PCon "TyRow" (PVar "es") (PVar "tl") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(row ")) (EApp (EApp (EApp (EVar "rowCanon") (EVar "rvs")) (EVar "es")) (EVar "tl"))) (ELit (LString ")")))) (clause ((PCon "TyAuth" (PVar "ps") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(auth ")) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "ps"))) (ELit (LString ")")))) (clause ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(named ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")")))) (clause ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(qual ")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ns")))) (ELit (LString ")")))) (clause ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(=> ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "constrCanon") (EVar "tvs")) (EVar "rvs"))) (EVar "cs")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "t")))) (ELit (LString ")")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "constrCanon" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyCon "String")))))
(DFunDef false "constrCanon" ((PVar "tvs") (PVar "rvs") (PRec "Constraint" ((rf "constraintHead" (PVar "h")) (rf "constraintArgs" (PVar "args"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "tyCanonIn") (EVar "tvs")) (EVar "rvs"))) (EVar "args"))))) (ELit (LString "]"))))
(DTypeSig false "rowCanon" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rowCanon" ((PVar "rvs") (PVar "es") (PVar "tl")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "{")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "rowAtomCanon")) (EVar "es")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "rowTailCanon") (EVar "rvs")) (EVar "tl")))) (ELit (LString "}"))))
(DTypeSig false "rowAtomCanon" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "rowAtomCanon" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig false "rowTailCanon" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "rowTailCanon" ((PVar "rvs") (PVar "tls")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (ELit (LString " |%r")) (EApp (EVar "intToString") (EApp (EApp (EVar "indexIn") (EVar "v")) (EVar "rvs")))))) (EVar "tls"))))
(DTypeSig false "indexIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "indexIn" ((PVar "x") (PVar "xs")) (EApp (EApp (EApp (EVar "indexInGo") (EVar "x")) (EVar "xs")) (ELit (LInt 0))))
(DTypeSig false "indexInGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "indexInGo" (PWild (PList) PWild) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "indexInGo" ((PVar "x") (PCons (PVar "y") (PVar "ys")) (PVar "i")) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "indexInGo") (EVar "x")) (EVar "ys")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
