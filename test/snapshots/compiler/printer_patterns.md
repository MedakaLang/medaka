# META
source_lines=112
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_patterns.mdk — a pattern as source, with the parentheses its place
-- asks for.

import frontend.ast.{guardMissName, Lit(..), Pat(..), RecPatField(..)}
import tools.printer_doc.{Doc(..), text, sepBy, concatD}
import tools.printer_literals.{printLit}
import tools.printer_types.{printType}

export
printPat : Pat -> Doc
printPat (PVar x _ _) = text (if x == guardMissName then "_" else x)
printPat PWild = text "_"
printPat (PLoc _ p) = printPat p
printPat (PLit l) = printLit l
printPat (PCon c _ []) = text c
printPat (PCon c _ pats) =
  Cat
    (text "(")
    (Cat
      (text c)
      (Cat
        (concatD (map (p => Cat (text " ") (printPatAtom p)) pats))
        (text ")")))
printPat (PCons a b) =
  Cat (printPatAtom a) (Cat (text " :: ") (printPatNoBareOr b))
printPat (PTuple ps) =
  Cat (text "(") (Cat (sepBy (text ", ") (map printPatArm ps)) (text ")"))
printPat (PList ps) =
  Cat (text "[") (Cat (sepBy (text ", ") (map printPatListElem ps)) (text "]"))
printPat (POr ps) = sepBy (text " | ") (map printPatArm ps)
printPat (PAs x _ _ inner) = Cat (text x) (Cat (text "@") (printPatAtom inner))
printPat (PRec name _ [] False) = text (name ++ " {}")
printPat (PRec name _ fields rest) =
  let fieldDocs = map recPatFieldDoc fields
  let all = if rest then fieldDocs ++ [text "..."] else fieldDocs
  Cat (text name) (Cat (text " { ") (Cat (sepBy (text ", ") all) (text " }")))
printPat (PRng lo hi incl) =
  Cat (printLit lo) (Cat (text (if incl then "..=" else "..")) (printLit hi))
-- Always parenthesized: the parser reads an annotation only inside parentheses
-- in a binding position.
printPat (PAnn p t) =
  Cat
    (text "(")
    (Cat (printPatListElem p) (Cat (text " : ") (Cat (printType t) (text ")"))))

recPatFieldDoc : RecPatField -> Doc
recPatFieldDoc (RecPatField k _ _ None) = text k
recPatFieldDoc (RecPatField k _ _ (Some q)) =
  Cat (text k) (Cat (text " = ") (printPatNoBareOr q))

-- PCon with args already self-parenthesizes in printPat, so it is atom-safe.
-- A PRec with fields is NOT self-delimiting, so in atom position it must be
-- parenthesized.
export
printPatAtom : Pat -> Doc
printPatAtom (PVar x l bid) = printPat (PVar x l bid)
printPatAtom PWild = printPat PWild
printPatAtom (PLoc _ p) = printPatAtom p
printPatAtom (PLit l) = printPat (PLit l)
printPatAtom (PCon c org ps) = printPat (PCon c org ps)
printPatAtom (PTuple ps) = printPat (PTuple ps)
printPatAtom (PList ps) = printPat (PList ps)
printPatAtom (PRec n org fs r) =
  Cat (text "(") (Cat (printPat (PRec n org fs r)) (text ")"))
printPatAtom (PRng lo hi incl) = printPat (PRng lo hi incl)
printPatAtom (PAnn p t) = printPat (PAnn p t)
printPatAtom p = Cat (text "(") (Cat (printPat p) (text ")"))

-- The parameters of a lambda.  A constructor name in front takes the atoms after it as
-- its arguments, so a first parameter that is only a name keeps its parentheses when
-- others follow.
export
lamParamsDoc : List Pat -> Doc
lamParamsDoc (p :: rest@(_ :: _)) =
  let first =
    if isBareCtorPat p then
      Cat (text "(") (Cat (printPat p) (text ")"))
    else
      printPatAtom p
  sepBy (text " ") (first :: map printPatAtom rest)
lamParamsDoc pats = sepBy (text " ") (map printPatAtom pats)

isBareCtorPat : Pat -> Bool
isBareCtorPat (PLoc _ p) = isBareCtorPat p
isBareCtorPat (PCon _ _ []) = True
isBareCtorPat (PLit (LBool _)) = True
isBareCtorPat _ = False

-- An or-pattern in a cons tail or a do-bind or guard-bind pattern needs its
-- parentheses.  In a list or a record field it may stand bare, and is printed in
-- parentheses all the same, so that `|` never competes with `,`.
export
printPatNoBareOr : Pat -> Doc
printPatNoBareOr (POr ps) = Cat (text "(") (Cat (printPat (POr ps)) (text ")"))
printPatNoBareOr (PLoc _ p) = printPatNoBareOr p
printPatNoBareOr p = printPat p

-- A pattern between brackets, or after `if let`.
export
printPatListElem : Pat -> Doc
printPatListElem (POr ps) = printPatNoBareOr (POr ps)
printPatListElem (PLoc _ p) = printPatListElem p
printPatListElem p = printPatArm p

-- Top-of-a-match-arm pattern: an outer constructor application stands alone, so
-- `Some i =>` needs no parens; nested args still route through printPatAtom.
export
printPatArm : Pat -> Doc
printPatArm (PCon c _ (p :: ps)) =
  Cat (text c) (concatD (map (q => Cat (text " ") (printPatAtom q)) (p :: ps)))
printPatArm (PLoc _ p) = printPatArm p
printPatArm p = printPat p
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "sepBy" false) (mem "concatD" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "printLit" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "printType" false))))
(DTypeSig true "printPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPat" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (ELit (LString "_")) (EVar "x"))))
(DFunDef false "printPat" ((PCon "PWild")) (EApp (EVar "text") (ELit (LString "_"))))
(DFunDef false "printPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPat") (EVar "p")))
(DFunDef false "printPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PList))) (EApp (EVar "text") (EVar "c")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PVar "pats"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EVar "text") (ELit (LString ")")))))))
(DFunDef false "printPat" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatAtom") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " :: ")))) (EApp (EVar "printPatNoBareOr") (EVar "b")))))
(DFunDef false "printPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printPatArm")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "printPatListElem")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString "]"))))))
(DFunDef false "printPat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EVar "map") (EVar "printPatArm")) (EVar "ps"))))
(DFunDef false "printPat" ((PCon "PAs" (PVar "x") PWild PWild (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EVar "printPatAtom") (EVar "inner")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PList) (PCon "False"))) (EApp (EVar "text") (EBinOp "++" (EVar "name") (ELit (LString " {}")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PVar "fields") (PVar "rest"))) (EBlock (DoLet false false (PVar "fieldDocs") (EApp (EApp (EVar "map") (EVar "recPatFieldDoc")) (EVar "fields"))) (DoLet false false (PVar "all") (EIf (EVar "rest") (EBinOp "++" (EVar "fieldDocs") (EListLit (EApp (EVar "text") (ELit (LString "..."))))) (EVar "fieldDocs"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EVar "all"))) (EApp (EVar "text") (ELit (LString " }")))))))))
(DFunDef false "printPat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLit") (EVar "lo"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EVar "printLit") (EVar "hi")))))
(DFunDef false "printPat" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "recPatFieldDoc" (TyFun (TyCon "RecPatField") (TyCon "Doc")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "None"))) (EApp (EVar "text") (EVar "k")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "Some" (PVar "q")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printPatNoBareOr") (EVar "q")))))
(DTypeSig true "printPatAtom" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatAtom" ((PCon "PVar" (PVar "x") (PVar "l") (PVar "bid"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EVar "bid"))))
(DFunDef false "printPatAtom" ((PCon "PWild")) (EApp (EVar "printPat") (EVar "PWild")))
(DFunDef false "printPatAtom" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatAtom") (EVar "p")))
(DFunDef false "printPatAtom" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printPat") (EApp (EVar "PLit") (EVar "l"))))
(DFunDef false "printPatAtom" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PTuple") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PList" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PList") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EVar "fs")) (EVar "r")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatAtom" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl"))))
(DFunDef false "printPatAtom" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EVar "printPat") (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "t"))))
(DFunDef false "printPatAtom" ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig true "lamParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc")))
(DFunDef false "lamParamsDoc" ((PCons (PVar "p") (PAs "rest" (PCons PWild PWild)))) (EBlock (DoLet false false (PVar "first") (EIf (EApp (EVar "isBareCtorPat") (EVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPatAtom") (EVar "p")))) (DoExpr (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EBinOp "::" (EVar "first") (EApp (EApp (EVar "map") (EVar "printPatAtom")) (EVar "rest")))))))
(DFunDef false "lamParamsDoc" ((PVar "pats")) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "map") (EVar "printPatAtom")) (EVar "pats"))))
(DTypeSig false "isBareCtorPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBareCtorPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "isBareCtorPat") (EVar "p")))
(DFunDef false "isBareCtorPat" ((PCon "PCon" PWild PWild (PList))) (EVar "True"))
(DFunDef false "isBareCtorPat" ((PCon "PLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "isBareCtorPat" (PWild) (EVar "False"))
(DTypeSig true "printPatNoBareOr" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatNoBareOr" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EVar "POr") (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatNoBareOr" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatNoBareOr") (EVar "p")))
(DFunDef false "printPatNoBareOr" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
(DTypeSig true "printPatListElem" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatListElem" ((PCon "POr" (PVar "ps"))) (EApp (EVar "printPatNoBareOr") (EApp (EVar "POr") (EVar "ps"))))
(DFunDef false "printPatListElem" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatListElem") (EVar "p")))
(DFunDef false "printPatListElem" ((PVar "p")) (EApp (EVar "printPatArm") (EVar "p")))
(DTypeSig true "printPatArm" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatArm" ((PCon "PCon" (PVar "c") PWild (PCons (PVar "p") (PVar "ps")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "q"))))) (EBinOp "::" (EVar "p") (EVar "ps"))))))
(DFunDef false "printPatArm" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatArm") (EVar "p")))
(DFunDef false "printPatArm" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "sepBy" false) (mem "concatD" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "printLit" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "printType" false))))
(DTypeSig true "printPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPat" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (ELit (LString "_")) (EVar "x"))))
(DFunDef false "printPat" ((PCon "PWild")) (EApp (EVar "text") (ELit (LString "_"))))
(DFunDef false "printPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPat") (EVar "p")))
(DFunDef false "printPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PList))) (EApp (EVar "text") (EVar "c")))
(DFunDef false "printPat" ((PCon "PCon" (PVar "c") PWild (PVar "pats"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EVar "text") (ELit (LString ")")))))))
(DFunDef false "printPat" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatAtom") (EVar "a"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " :: ")))) (EApp (EVar "printPatNoBareOr") (EVar "b")))))
(DFunDef false "printPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatArm")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatListElem")) (EVar "ps")))) (EApp (EVar "text") (ELit (LString "]"))))))
(DFunDef false "printPat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatArm")) (EVar "ps"))))
(DFunDef false "printPat" ((PCon "PAs" (PVar "x") PWild PWild (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EVar "printPatAtom") (EVar "inner")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PList) (PCon "False"))) (EApp (EVar "text") (EBinOp "++" (EVar "name") (ELit (LString " {}")))))
(DFunDef false "printPat" ((PCon "PRec" (PVar "name") PWild (PVar "fields") (PVar "rest"))) (EBlock (DoLet false false (PVar "fieldDocs") (EApp (EApp (EMethodRef "map") (EVar "recPatFieldDoc")) (EVar "fields"))) (DoLet false false (PVar "all") (EIf (EVar "rest") (EBinOp "++" (EVar "fieldDocs") (EListLit (EApp (EVar "text") (ELit (LString "..."))))) (EVar "fieldDocs"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EDictApp "all"))) (EApp (EVar "text") (ELit (LString " }")))))))))
(DFunDef false "printPat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLit") (EVar "lo"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EVar "printLit") (EVar "hi")))))
(DFunDef false "printPat" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printType") (EVar "t"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "recPatFieldDoc" (TyFun (TyCon "RecPatField") (TyCon "Doc")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "None"))) (EApp (EVar "text") (EVar "k")))
(DFunDef false "recPatFieldDoc" ((PCon "RecPatField" (PVar "k") PWild PWild (PCon "Some" (PVar "q")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printPatNoBareOr") (EVar "q")))))
(DTypeSig true "printPatAtom" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatAtom" ((PCon "PVar" (PVar "x") (PVar "l") (PVar "bid"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EVar "bid"))))
(DFunDef false "printPatAtom" ((PCon "PWild")) (EApp (EVar "printPat") (EVar "PWild")))
(DFunDef false "printPatAtom" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatAtom") (EVar "p")))
(DFunDef false "printPatAtom" ((PCon "PLit" (PVar "l"))) (EApp (EVar "printPat") (EApp (EVar "PLit") (EVar "l"))))
(DFunDef false "printPatAtom" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PTuple") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PList" (PVar "ps"))) (EApp (EVar "printPat") (EApp (EVar "PList") (EVar "ps"))))
(DFunDef false "printPatAtom" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EVar "fs")) (EVar "r")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatAtom" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EVar "printPat") (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl"))))
(DFunDef false "printPatAtom" ((PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EVar "printPat") (EApp (EApp (EVar "PAnn") (EVar "p")) (EVar "t"))))
(DFunDef false "printPatAtom" ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig true "lamParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc")))
(DFunDef false "lamParamsDoc" ((PCons (PVar "p") (PAs "rest" (PCons PWild PWild)))) (EBlock (DoLet false false (PVar "first") (EIf (EApp (EVar "isBareCtorPat") (EVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "p"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPatAtom") (EVar "p")))) (DoExpr (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EBinOp "::" (EVar "first") (EApp (EApp (EMethodRef "map") (EVar "printPatAtom")) (EVar "rest")))))))
(DFunDef false "lamParamsDoc" ((PVar "pats")) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EMethodRef "map") (EVar "printPatAtom")) (EVar "pats"))))
(DTypeSig false "isBareCtorPat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isBareCtorPat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "isBareCtorPat") (EVar "p")))
(DFunDef false "isBareCtorPat" ((PCon "PCon" PWild PWild (PList))) (EVar "True"))
(DFunDef false "isBareCtorPat" ((PCon "PLit" (PCon "LBool" PWild))) (EVar "True"))
(DFunDef false "isBareCtorPat" (PWild) (EVar "False"))
(DTypeSig true "printPatNoBareOr" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatNoBareOr" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EApp (EVar "POr") (EVar "ps")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printPatNoBareOr" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatNoBareOr") (EVar "p")))
(DFunDef false "printPatNoBareOr" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
(DTypeSig true "printPatListElem" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatListElem" ((PCon "POr" (PVar "ps"))) (EApp (EVar "printPatNoBareOr") (EApp (EVar "POr") (EVar "ps"))))
(DFunDef false "printPatListElem" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatListElem") (EVar "p")))
(DFunDef false "printPatListElem" ((PVar "p")) (EApp (EVar "printPatArm") (EVar "p")))
(DTypeSig true "printPatArm" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printPatArm" ((PCon "PCon" (PVar "c") PWild (PCons (PVar "p") (PVar "ps")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "q"))))) (EBinOp "::" (EVar "p") (EVar "ps"))))))
(DFunDef false "printPatArm" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "printPatArm") (EVar "p")))
(DFunDef false "printPatArm" ((PVar "p")) (EApp (EVar "printPat") (EVar "p")))
