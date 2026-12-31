# META
source_lines=182
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_types.mdk — a type as source: as a document, and on one line
-- (`ppTy`).

import frontend.ast.{
  EffAtomTy, qualifierSource, effAtomSurface, binderDomainSurface, Ty(..),
  Constraint(..), authTermsSurface
}
import support.util.{joinWith, isEmptyL}
import tools.printer_doc.{Doc(..), text, group, nest, sepBy, concatD}
import tools.printer_literals.{escStringLit}

-- The bare tuple type constructors round-trip as `(,)`/`(,,)`/… — the parser
-- lowers those to `TyCon "__tupleN__"`, so the printer must render that
-- internal name back to the surface spelling.
tyConSurface : String -> String
tyConSurface "__tuple2__" = "(,)"
tyConSurface "__tuple3__" = "(,,)"
tyConSurface "__tuple4__" = "(,,,)"
tyConSurface "__tuple5__" = "(,,,,)"
tyConSurface "__tuple6__" = "(,,,,,)"
tyConSurface "__tuple7__" = "(,,,,,,)"
tyConSurface "__tuple8__" = "(,,,,,,,)"
tyConSurface n = n

export
printType : Ty -> Doc
printType (TyCon { tyConName = n }) = text (tyConSurface n)
printType (TyVar n) = text n
printType (TyApp a b) =
  Cat (printTypeAppLhs a) (Cat (text " ") (printTypeAtom b))
printType (TyFun a b) =
  Cat (printTypeFunLhs a) (Cat (text " -> ") (printType b))
printType (TyTuple ts) =
  Cat (text "(") (Cat (sepBy (text ", ") (map printType ts)) (text ")"))
printType (TyEffect es tail t) =
  let inside = effectInside es tail
  Cat (text "<") (Cat inside (Cat (text "> ") (printRowResult t)))
printType (TyRow [] (a :: b :: rest) _) =
  Cat (text "(") (Cat (text (joinWith " | " (a :: b :: rest))) (text ")"))
printType (TyRow es tail _) =
  Cat (text "<") (Cat (effectInside es tail) (text ">"))
printType (TyAuth ps _) = text (authTermsSurface escStringLit ps)
printType (TyConstrained cs t) =
  Cat (constraintsDoc cs) (Cat (text " => ") (printType t))
printType (TyNamed n t d) =
  Cat
    (text "(")
    (Cat
      (text n)
      (Cat (text " : ") (Cat (printType t) (text "\{binderDomainSurface d})"))))
-- `Result String @a` qualifies the whole application, so an application
-- needs no parentheses under the qualifier.
printType (TyQual t ns _) =
  Cat (printTypeAppLhs t) (text " \{qualifierSource escStringLit ns}")

constraintsDoc : List Constraint -> Doc
constraintsDoc [c] = printConstraint c
constraintsDoc cs =
  Cat (text "(") (Cat (sepBy (text ", ") (map printConstraint cs)) (text ")"))

-- A type in SIGNATURE position: one line when it fits, else one arrow per
-- line with the arrow TRAILING (`A ->` / `B ->` / `C`), the constraint list
-- ending the first line (`name : (C a) =>`).  A function type nested in an
-- argument stays flat.
export
sigTypeDoc : Ty -> Doc
sigTypeDoc (TyConstrained cs t) =
  group
    (Cat
      (constraintsDoc cs)
      (Cat (text " =>") (nest (Cat Line (arrowChain t)))))
sigTypeDoc t = group (nest (arrowChain t))

arrowChain : Ty -> Doc
arrowChain (TyFun a b) =
  Cat (printTypeFunLhs a) (Cat (text " ->") (Cat Line (arrowChain b)))
arrowChain t = printType t

effectInside : List EffAtomTy -> List String -> Doc
effectInside es [] = sepBy (text ", ") (map effAtomDoc es)
effectInside [] tails = text (joinWith " | " tails)
effectInside es tails =
  Cat
    (sepBy (text ", ") (map effAtomDoc es))
    (Cat (text " | ") (text (joinWith " | " tails)))

-- one row atom as a Doc: the label, or label + space + its written parameter.
effAtomDoc : EffAtomTy -> Doc
effAtomDoc a = text (effAtomSurface escStringLit a)

printConstraint : Constraint -> Doc
printConstraint (Constraint { constraintHead = iface, constraintArgs = args }) =
  Cat (text iface) (concatD (map (a => Cat (text " ") (printTypeAtom a)) args))

-- The type a row wraps: `<L p> String @p` parses as the row over the
-- qualified type, so a qualifier needs no parentheses there (it does as the
-- head of an application, `(Result String @a) E`).
printRowResult : Ty -> Doc
printRowResult (TyQual t ns l) = printType (TyQual t ns l)
printRowResult t = printTypeAppLhs t

export
printTypeAtom : Ty -> Doc
printTypeAtom (TyCon { tyConName = n }) = text (tyConSurface n)
printTypeAtom (TyVar n) = text n
printTypeAtom (TyTuple ts) = printType (TyTuple ts)
-- A bare row atom is already a complete atom (`<Stdout>`) — print it bare.
printTypeAtom (TyRow es tail loc) = printType (TyRow es tail loc)
printTypeAtom (TyAuth p loc) = printType (TyAuth p loc)
-- A binder already carries its own parentheses.
printTypeAtom (TyNamed n t d) = printType (TyNamed n t d)
-- A row in argument position keeps its parentheses, which hold the type it wraps
-- (`Foo (<Stdout> Int)`).
printTypeAtom t = Cat (text "(") (Cat (printType t) (text ")"))

printTypeFunLhs : Ty -> Doc
printTypeFunLhs (TyFun a b) =
  Cat (text "(") (Cat (printType (TyFun a b)) (text ")"))
printTypeFunLhs (TyConstrained cs t) =
  Cat (text "(") (Cat (printType (TyConstrained cs t)) (text ")"))
-- `<L> a -> b` reads as the row over the whole arrow.
printTypeFunLhs (TyEffect es tail t) =
  Cat (text "(") (Cat (printType (TyEffect es tail t)) (text ")"))
printTypeFunLhs t = printType t

-- Left operand of a TyApp: a nested TyApp prints bare; anything else as an atom.
printTypeAppLhs : Ty -> Doc
printTypeAppLhs (TyApp a b) = printType (TyApp a b)
printTypeAppLhs t = printTypeAtom t

-- A type on one line, parenthesised by the level of its place: 0 at the top, 1 left of an
-- arrow, 2 as an argument.
export
ppTy : Ty -> String
ppTy t = ppTyPrec 0 t

ppTyPrec : Int -> Ty -> String
ppTyPrec _ (TyCon { tyConName = s }) = tyConSurface s
ppTyPrec _ (TyVar s) = s
ppTyPrec _ (TyTuple ts) = "(" ++ joinWith ", " (map (ppTyPrec 0) ts) ++ ")"
ppTyPrec p (TyApp f x) =
  let s = "\{ppTyPrec 1 f} \{ppTyPrec 2 x}"
  if p >= 2 then "(" ++ s ++ ")" else s
ppTyPrec p (TyFun a b) =
  let s = "\{ppTyPrec 1 a} -> \{ppTyPrec 0 b}"
  if p >= 1 then "(" ++ s ++ ")" else s
ppTyPrec p (TyEffect effs tail t) =
  let inside = ppEffInside effs tail
  let s = "<\{inside}> \{ppTyPrec 0 t}"
  if p >= 1 then "(" ++ s ++ ")" else s
-- `ppTyP` of doc.mdk has this clause too; it renders constraints and effects its own way.
-- lint-disable-next-line rule-duplicate-body
ppTyPrec _ (TyRow [] (a :: b :: rest) _) =
  "(\{joinWith " | " (a :: b :: rest)})"
ppTyPrec _ (TyRow effs tail _) = "<\{ppEffInside effs tail}>"
ppTyPrec _ (TyAuth ps _) = authTermsSurface escStringLit ps
ppTyPrec _ (TyNamed n t d) = "(\{n} : \{ppTyPrec 0 t}\{binderDomainSurface d})"
-- A qualified type that is an argument keeps its parentheses, as in doc.mdk.
ppTyPrec p (TyQual t ns _) =
  let s = "\{ppTyPrec 2 t} \{qualifierSource escStringLit ns}"
  if p >= 2 then "(\{s})" else s
ppTyPrec _ (TyConstrained cs t) =
  let csStr = match cs
    [c] => ppConstr c
    _ => "(" ++ joinWith ", " (map ppConstr cs) ++ ")"
  "\{csStr} => \{ppTyPrec 0 t}"

ppEffInside : List EffAtomTy -> List String -> String
ppEffInside effs [] = joinWith ", " (map ppEffAtom effs)
ppEffInside [] tails = joinWith " | " tails
ppEffInside effs tails =
  "\{joinWith ", " (map ppEffAtom effs)} | \{joinWith " | " tails}"

ppEffAtom : EffAtomTy -> String
ppEffAtom a = effAtomSurface escStringLit a

ppConstr : Constraint -> String
ppConstr (Constraint { constraintHead = iface, constraintArgs = args }) =
  if isEmptyL args then
    iface
  else
    "\{iface} \{joinWith " " (map (ppTyPrec 2) args)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" false) (mem "qualifierSource" false) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "Ty" true) (mem "Constraint" true) (mem "authTermsSurface" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "nest" false) (mem "sepBy" false) (mem "concatD" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "escStringLit" false))))
(DTypeSig false "tyConSurface" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple2__"))) (ELit (LString "(,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple3__"))) (ELit (LString "(,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple4__"))) (ELit (LString "(,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple5__"))) (ELit (LString "(,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple6__"))) (ELit (LString "(,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple7__"))) (ELit (LString "(,,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple8__"))) (ELit (LString "(,,,,,,,)")))
(DFunDef false "tyConSurface" ((PVar "n")) (EVar "n"))
(DTypeSig true "printType" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printType" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printType" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printType" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " -> ")))) (EApp (EVar "printType") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printType")) (EVar "ts")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EVar "inside")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "> ")))) (EApp (EVar "printRowResult") (EVar "t"))))))))
(DFunDef false "printType" ((PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyRow" (PVar "es") (PVar "tail") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (EApp (EVar "text") (ELit (LString ">"))))))
(DFunDef false "printType" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EVar "text") (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps"))))
(DFunDef false "printType" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printType" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")")))))))))
(DFunDef false "printType" ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString ""))))))
(DTypeSig false "constraintsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Doc")))
(DFunDef false "constraintsDoc" ((PList (PVar "c"))) (EApp (EVar "printConstraint") (EVar "c")))
(DFunDef false "constraintsDoc" ((PVar "cs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printConstraint")) (EVar "cs")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig true "sigTypeDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "sigTypeDoc" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =>")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "t"))))))))
(DFunDef false "sigTypeDoc" ((PVar "t")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "arrowChain") (EVar "t")))))
(DTypeSig false "arrowChain" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "arrowChain" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ->")))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "b"))))))
(DFunDef false "arrowChain" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "effectInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc"))))
(DFunDef false "effectInside" ((PVar "es") (PList)) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "effAtomDoc")) (EVar "es"))))
(DFunDef false "effectInside" ((PList) (PVar "tails")) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))
(DFunDef false "effectInside" ((PVar "es") (PVar "tails")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "effAtomDoc")) (EVar "es")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))))
(DTypeSig false "effAtomDoc" (TyFun (TyCon "EffAtomTy") (TyCon "Doc")))
(DFunDef false "effAtomDoc" ((PVar "a")) (EApp (EVar "text") (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a"))))
(DTypeSig false "printConstraint" (TyFun (TyCon "Constraint") (TyCon "Doc")))
(DFunDef false "printConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "a"))))) (EVar "args")))))
(DTypeSig false "printRowResult" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printRowResult" ((PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "ns")) (EVar "l"))))
(DFunDef false "printRowResult" ((PVar "t")) (EApp (EVar "printTypeAppLhs") (EVar "t")))
(DTypeSig true "printTypeAtom" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAtom" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printTypeAtom" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printTypeAtom" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "printType") (EApp (EVar "TyTuple") (EVar "ts"))))
(DFunDef false "printTypeAtom" ((PCon "TyRow" (PVar "es") (PVar "tail") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "tail")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyAuth" (PVar "p") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "d"))))
(DFunDef false "printTypeAtom" ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "printTypeFunLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeFunLhs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tail")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "printTypeAppLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAppLhs" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))))
(DFunDef false "printTypeAppLhs" ((PVar "t")) (EApp (EVar "printTypeAtom") (EVar "t")))
(DTypeSig true "ppTy" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTy" ((PVar "t")) (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))
(DTypeSig false "ppTyPrec" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ppTyPrec" (PWild (PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EApp (EVar "tyConSurface") (EVar "s")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyVar" (PVar "s"))) (EVar "s"))
(DFunDef false "ppTyPrec" (PWild (PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyPrec") (ELit (LInt 0)))) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "x")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "b")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail"))) (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "csStr") (EMatch (EVar "cs") (arm (PList (PVar "c")) () (EApp (EVar "ppConstr") (EVar "c"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppConstr")) (EVar "cs")))) (ELit (LString ")")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "csStr"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))))))
(DTypeSig false "ppEffInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInside" ((PVar "effs") (PList)) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppEffAtom")) (EVar "effs"))))
(DFunDef false "ppEffInside" ((PList) (PVar "tails")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))
(DFunDef false "ppEffInside" ((PVar "effs") (PVar "tails")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppEffAtom")) (EVar "effs"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ""))))
(DTypeSig false "ppEffAtom" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtom" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a")))
(DTypeSig false "ppConstr" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstr" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EIf (EApp (EVar "isEmptyL") (EVar "args")) (EVar "iface") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "ppTyPrec") (ELit (LInt 2)))) (EVar "args"))))) (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" false) (mem "qualifierSource" false) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "Ty" true) (mem "Constraint" true) (mem "authTermsSurface" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "nest" false) (mem "sepBy" false) (mem "concatD" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "escStringLit" false))))
(DTypeSig false "tyConSurface" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple2__"))) (ELit (LString "(,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple3__"))) (ELit (LString "(,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple4__"))) (ELit (LString "(,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple5__"))) (ELit (LString "(,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple6__"))) (ELit (LString "(,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple7__"))) (ELit (LString "(,,,,,,)")))
(DFunDef false "tyConSurface" ((PLit (LString "__tuple8__"))) (ELit (LString "(,,,,,,,)")))
(DFunDef false "tyConSurface" ((PVar "n")) (EVar "n"))
(DTypeSig true "printType" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printType" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printType" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printType" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " -> ")))) (EApp (EVar "printType") (EVar "b")))))
(DFunDef false "printType" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printType")) (EVar "ts")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EVar "inside")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "> ")))) (EApp (EVar "printRowResult") (EVar "t"))))))))
(DFunDef false "printType" ((PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printType" ((PCon "TyRow" (PVar "es") (PVar "tail") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "<")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "effectInside") (EVar "es")) (EVar "tail"))) (EApp (EVar "text") (ELit (LString ">"))))))
(DFunDef false "printType" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EVar "text") (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps"))))
(DFunDef false "printType" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printType" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")")))))))))
(DFunDef false "printType" ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeAppLhs") (EVar "t"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString ""))))))
(DTypeSig false "constraintsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Doc")))
(DFunDef false "constraintsDoc" ((PList (PVar "c"))) (EApp (EVar "printConstraint") (EVar "c")))
(DFunDef false "constraintsDoc" ((PVar "cs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printConstraint")) (EVar "cs")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig true "sigTypeDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "sigTypeDoc" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "constraintsDoc") (EVar "cs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =>")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "t"))))))))
(DFunDef false "sigTypeDoc" ((PVar "t")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "arrowChain") (EVar "t")))))
(DTypeSig false "arrowChain" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "arrowChain" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printTypeFunLhs") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ->")))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "arrowChain") (EVar "b"))))))
(DFunDef false "arrowChain" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "effectInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc"))))
(DFunDef false "effectInside" ((PVar "es") (PList)) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "effAtomDoc")) (EVar "es"))))
(DFunDef false "effectInside" ((PList) (PVar "tails")) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))
(DFunDef false "effectInside" ((PVar "es") (PVar "tails")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "effAtomDoc")) (EVar "es")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))))))
(DTypeSig false "effAtomDoc" (TyFun (TyCon "EffAtomTy") (TyCon "Doc")))
(DFunDef false "effAtomDoc" ((PVar "a")) (EApp (EVar "text") (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a"))))
(DTypeSig false "printConstraint" (TyFun (TyCon "Constraint") (TyCon "Doc")))
(DFunDef false "printConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "a"))))) (EVar "args")))))
(DTypeSig false "printRowResult" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printRowResult" ((PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EVar "ns")) (EVar "l"))))
(DFunDef false "printRowResult" ((PVar "t")) (EApp (EVar "printTypeAppLhs") (EVar "t")))
(DTypeSig true "printTypeAtom" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAtom" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "text") (EApp (EVar "tyConSurface") (EVar "n"))))
(DFunDef false "printTypeAtom" ((PCon "TyVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printTypeAtom" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "printType") (EApp (EVar "TyTuple") (EVar "ts"))))
(DFunDef false "printTypeAtom" ((PCon "TyRow" (PVar "es") (PVar "tail") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "tail")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyAuth" (PVar "p") (PVar "loc"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "loc"))))
(DFunDef false "printTypeAtom" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EVar "t")) (EVar "d"))))
(DFunDef false "printTypeAtom" ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "printTypeFunLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeFunLhs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tail")) (EVar "t")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printTypeFunLhs" ((PVar "t")) (EApp (EVar "printType") (EVar "t")))
(DTypeSig false "printTypeAppLhs" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "printTypeAppLhs" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EVar "printType") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))))
(DFunDef false "printTypeAppLhs" ((PVar "t")) (EApp (EVar "printTypeAtom") (EVar "t")))
(DTypeSig true "ppTy" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTy" ((PVar "t")) (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))
(DTypeSig false "ppTyPrec" (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ppTyPrec" (PWild (PRec "TyCon" ((rf "tyConName" (PVar "s"))) false)) (EApp (EVar "tyConSurface") (EVar "s")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyVar" (PVar "s"))) (EVar "s"))
(DFunDef false "ppTyPrec" (PWild (PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyPrec") (ELit (LInt 0)))) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyApp" (PVar "f") (PVar "x"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "f")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "x")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 1))) (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "b")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail"))) (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInside") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStringLit")) (EVar "ps")))
(DFunDef false "ppTyPrec" (PWild (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTyPrec" ((PVar "p") (PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBlock (DoLet false false (PVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 2))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStringLit")) (EVar "ns")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp ">=" (EVar "p") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))) (EVar "s")))))
(DFunDef false "ppTyPrec" (PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "csStr") (EMatch (EVar "cs") (arm (PList (PVar "c")) () (EApp (EVar "ppConstr") (EVar "c"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppConstr")) (EVar "cs")))) (ELit (LString ")")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "csStr"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTyPrec") (ELit (LInt 0))) (EVar "t")))) (ELit (LString ""))))))
(DTypeSig false "ppEffInside" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInside" ((PVar "effs") (PList)) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppEffAtom")) (EVar "effs"))))
(DFunDef false "ppEffInside" ((PList) (PVar "tails")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))
(DFunDef false "ppEffInside" ((PVar "effs") (PVar "tails")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppEffAtom")) (EVar "effs"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ""))))
(DTypeSig false "ppEffAtom" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtom" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStringLit")) (EVar "a")))
(DTypeSig false "ppConstr" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstr" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EIf (EApp (EVar "isEmptyL") (EVar "args")) (EVar "iface") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppTyPrec") (ELit (LInt 2)))) (EVar "args"))))) (ELit (LString "")))))
