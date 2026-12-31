# META
source_lines=142
stages=DESUGAR,MARK
# SOURCE
-- tc_lambda_hint: what a refusal at a lambda parameter says of the parameter.
--
-- A lambda parameter with no written type takes its type from its uses and from the value
-- the lambda is given: a use as plain text, or a list of plain texts piped to it, makes it
-- a type that reaches a whole domain.  An effect or authority refusal at a use of such a
-- parameter says to write the type at the binder, where a refusal that remains names the
-- value that does not fit.
--
-- The parameters are those of a lambda the source writes.  The lambdas of a `do` bind,
-- of a section and of a local function are built without a span of their own, or their
-- parameters without one, and are not among them.  A binder's written type reaches this
-- tree as an annotation of the name, so a parameter whose name is annotated anywhere is
-- not one either.

import types.tc_error_causes.{localBinding}
import frontend.ast.{
  Decl, Expr(..), Loc(..), NameRef(..), Pat(..), stripLocE, writtenLoc
}
import frontend.ast_walk.{childExprs, declBodies, DeclBody(..)}
import list.{head}
import string.{contains, split, stripPrefix}
import support.diag_codes.{DiagCode(..)}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import types.publish.{TcDiag(..)}

-- The errors [diags] of the module [decls], each refusal at a bound that is at a use of
-- a lambda parameter with no written type saying so in its help.
export
lambdaParamHelps : List Decl -> List TcDiag -> List TcDiag
lambdaParamHelps decls diags =
  if any refusesAtBound diags then
    let uses = parameterUses decls
    map (helpAt uses) diags
  else
    diags

-- An authority refusal is one at a bound.  An effect leak is one when it performs the
-- whole of a label that its row holds under a bound: the value at its place reaches the
-- whole domain, which a written type would narrow.  A leak of a label the row does not
-- hold, or of a narrower bound the function called writes itself, says nothing of that
-- value.  A function called that writes the whole label itself is not told apart.
refusesAtBound : TcDiag -> Bool
refusesAtBound (TcDiag TAuthority _ _ _ _ _ _) = True
refusesAtBound (TcDiag TEffectLeak _ _ msg _ _ _) = leakOfWholeHeldLabel msg
refusesAtBound _ = False

-- Whether the effect leak message [msg] performs the whole of a label that its row
-- holds.  The wording is `types.tc_unify_rows.effectLeakMsg`'s, "performs <A> where only <B>
-- is allowed": a message worded otherwise is no such leak, so a change of that wording
-- ends this help and nothing else.
leakOfWholeHeldLabel : String -> Bool
leakOfWholeHeldLabel msg = match split "> where only <" msg
  [before, after] => match (
    stripPrefix "performs <" before,
    split "> is allowed" after,
  )
    (Some performed, allowed :: _) =>
      let held = map labelOf (split ", " allowed)
      any
        (atom => isBareLabel atom && any (== atom) held)
        (split ", " performed)
    _ => False
  _ => False

-- Whether [atom] is a label with no bound.  The split at `", "` also cuts a set bound
-- into pieces, which hold a quote or a brace.
isBareLabel : String -> Bool
isBareLabel atom = not (any (mark => contains mark atom) [" ", "\"", "{", "}"])

-- The label of an atom as a row prints it, a label and then its bound.
labelOf : String -> String
labelOf atom = optionOr atom (head (split " " atom))

helpAt : OrdMap String -> TcDiag -> TcDiag
helpAt uses (d@(TcDiag code sev (Some loc) msg help fix behind)) =
  match omLookup (spanKey loc) uses
    Some name if refusesAtBound d =>
      let hint = parameterHelp name
      let both = match help
        Some h => "\{h}; \{hint}"
        None => hint
      TcDiag code sev (Some loc) msg (Some both) fix behind
    _ => d
helpAt _ d = d

parameterHelp : String -> String
parameterHelp name =
  "`\{name}` is a lambda parameter with no type written, so its type comes from how it is used and from what it is given; write the type at the binder, as `(\{name} : T) =>`"

-- What the walk of a module's bodies has found: the parameters and the annotated names by
-- binder, and each use of a local with its span.
data Found = Found {
  fdParams : OrdMap String,
  fdAnnotated : OrdMap Unit,
  fdUses : List (Loc, String),
}

-- The name of the parameter used at each span.
parameterUses : List Decl -> OrdMap String
parameterUses decls =
  let bodies =
    flatMap (d => map ((DeclBody _ body) => body) (declBodies d)) decls
  let found =
    fold
      visit
      Found { fdParams = omEmpty, fdAnnotated = omEmpty, fdUses = [] }
      bodies
  fold
    (acc (loc, binder) => match omLookup binder found.fdParams
      Some name if isNone (omLookup binder found.fdAnnotated) =>
        omInsert (spanKey loc) name acc
      _ => acc)
    omEmpty
    found.fdUses

visit : Found -> Expr -> Found
visit found e = fold visit (note found e) (childExprs e)

note : Found -> Expr -> Found
note found (ELoc loc (ELam ps _)) =
  if isSome (writtenLoc loc) then fold noteParam found ps else found
note found (ELoc loc (ERef _ (Local b))) =
  Found { found | fdUses = (loc, localBinding b) :: found.fdUses }
note found (EAnnot inner _) = match stripLocE inner
  ERef _ (Local b) => Found { found |
    fdAnnotated = omInsert (localBinding b) () found.fdAnnotated,
  }
  _ => found
note found _ = found

noteParam : Found -> Pat -> Found
noteParam found (PLoc _ p) = noteParam found p
noteParam found (PVar name loc b) =
  if isSome (writtenLoc loc) then
    Found { found | fdParams = omInsert (localBinding b) name found.fdParams }
  else
    found
noteParam found _ = found

spanKey : Loc -> String
spanKey (Loc _ line col endLine endCol) =
  "\{intToString line}:\{intToString col}:\{intToString endLine}:\{intToString endCol}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_error_causes") ((mem "localBinding" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Expr" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" true) (mem "stripLocE" false) (mem "writtenLoc" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false) (mem "declBodies" false) (mem "DeclBody" true))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "split" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true))))
(DTypeSig true "lambdaParamHelps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "lambdaParamHelps" ((PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EVar "any") (EVar "refusesAtBound")) (EVar "diags")) (EBlock (DoLet false false (PVar "uses") (EApp (EVar "parameterUses") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "helpAt") (EVar "uses"))) (EVar "diags")))) (EVar "diags")))
(DTypeSig false "refusesAtBound" (TyFun (TyCon "TcDiag") (TyCon "Bool")))
(DFunDef false "refusesAtBound" ((PCon "TcDiag" (PCon "TAuthority") PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "refusesAtBound" ((PCon "TcDiag" (PCon "TEffectLeak") PWild PWild (PVar "msg") PWild PWild PWild)) (EApp (EVar "leakOfWholeHeldLabel") (EVar "msg")))
(DFunDef false "refusesAtBound" (PWild) (EVar "False"))
(DTypeSig false "leakOfWholeHeldLabel" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "leakOfWholeHeldLabel" ((PVar "msg")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "> where only <"))) (EVar "msg")) (arm (PList (PVar "before") (PVar "after")) () (EMatch (ETuple (EApp (EApp (EVar "stripPrefix") (ELit (LString "performs <"))) (EVar "before")) (EApp (EApp (EVar "split") (ELit (LString "> is allowed"))) (EVar "after"))) (arm (PTuple (PCon "Some" (PVar "performed")) (PCons (PVar "allowed") PWild)) () (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "map") (EVar "labelOf")) (EApp (EApp (EVar "split") (ELit (LString ", "))) (EVar "allowed")))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "atom")) (EBinOp "&&" (EApp (EVar "isBareLabel") (EVar "atom")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "atom")))) (EVar "held"))))) (EApp (EApp (EVar "split") (ELit (LString ", "))) (EVar "performed")))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isBareLabel" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBareLabel" ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "atom")))) (EListLit (ELit (LString " ")) (ELit (LString "\"")) (ELit (LString "{")) (ELit (LString "}"))))))
(DTypeSig false "labelOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "labelOf" ((PVar "atom")) (EApp (EApp (EVar "optionOr") (EVar "atom")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "atom")))))
(DTypeSig false "helpAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "helpAt" ((PVar "uses") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "spanKey") (EVar "loc"))) (EVar "uses")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "refusesAtBound") (EVar "d")))) (EBlock (DoLet false false (PVar "hint") (EApp (EVar "parameterHelp") (EVar "name"))) (DoLet false false (PVar "both") (EMatch (EVar "help") (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "hint")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "both"))) (EVar "fix")) (EVar "behind"))))) (arm PWild () (EVar "d"))))
(DFunDef false "helpAt" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "parameterHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parameterHelp" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a lambda parameter with no type written, so its type comes from how it is used and from what it is given; write the type at the binder, as `("))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : T) =>`"))))
(DData Private "Found" () ((variant "Found" (ConNamed (field "fdParams" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fdAnnotated" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "fdUses" (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))))))) ())
(DTypeSig false "parameterUses" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "parameterUses" ((PVar "decls")) (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "map") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EVar "body"))) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls"))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "fold") (EVar "visit")) (ERecordCreate "Found" ((fa "fdParams" (EVar "omEmpty")) (fa "fdAnnotated" (EVar "omEmpty")) (fa "fdUses" (EListLit))))) (EVar "bodies"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "loc") (PVar "binder"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "binder")) (EFieldAccess (EVar "found") "fdParams")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "omLookup") (EVar "binder")) (EFieldAccess (EVar "found") "fdAnnotated"))))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "spanKey") (EVar "loc"))) (EVar "name")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "found") "fdUses")))))
(DTypeSig false "visit" (TyFun (TyCon "Found") (TyFun (TyCon "Expr") (TyCon "Found"))))
(DFunDef false "visit" ((PVar "found") (PVar "e")) (EApp (EApp (EApp (EVar "fold") (EVar "visit")) (EApp (EApp (EVar "note") (EVar "found")) (EVar "e"))) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "note" (TyFun (TyCon "Found") (TyFun (TyCon "Expr") (TyCon "Found"))))
(DFunDef false "note" ((PVar "found") (PCon "ELoc" (PVar "loc") (PCon "ELam" (PVar "ps") PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "writtenLoc") (EVar "loc"))) (EApp (EApp (EApp (EVar "fold") (EVar "noteParam")) (EVar "found")) (EVar "ps")) (EVar "found")))
(DFunDef false "note" ((PVar "found") (PCon "ELoc" (PVar "loc") (PCon "ERef" PWild (PCon "Local" (PVar "b"))))) (EVariantUpdate "Found" (EVar "found") ((fa "fdUses" (EBinOp "::" (ETuple (EVar "loc") (EApp (EVar "localBinding") (EVar "b"))) (EFieldAccess (EVar "found") "fdUses"))))))
(DFunDef false "note" ((PVar "found") (PCon "EAnnot" (PVar "inner") PWild)) (EMatch (EApp (EVar "stripLocE") (EVar "inner")) (arm (PCon "ERef" PWild (PCon "Local" (PVar "b"))) () (EVariantUpdate "Found" (EVar "found") ((fa "fdAnnotated" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (ELit LUnit)) (EFieldAccess (EVar "found") "fdAnnotated")))))) (arm PWild () (EVar "found"))))
(DFunDef false "note" ((PVar "found") PWild) (EVar "found"))
(DTypeSig false "noteParam" (TyFun (TyCon "Found") (TyFun (TyCon "Pat") (TyCon "Found"))))
(DFunDef false "noteParam" ((PVar "found") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "noteParam") (EVar "found")) (EVar "p")))
(DFunDef false "noteParam" ((PVar "found") (PCon "PVar" (PVar "name") (PVar "loc") (PVar "b"))) (EIf (EApp (EVar "isSome") (EApp (EVar "writtenLoc") (EVar "loc"))) (EVariantUpdate "Found" (EVar "found") ((fa "fdParams" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "name")) (EFieldAccess (EVar "found") "fdParams"))))) (EVar "found")))
(DFunDef false "noteParam" ((PVar "found") PWild) (EVar "found"))
(DTypeSig false "spanKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "spanKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endLine")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endCol")))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_error_causes") ((mem "localBinding" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Expr" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" true) (mem "stripLocE" false) (mem "writtenLoc" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false) (mem "declBodies" false) (mem "DeclBody" true))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "split" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true))))
(DTypeSig true "lambdaParamHelps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "lambdaParamHelps" ((PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EDictApp "any") (EVar "refusesAtBound")) (EVar "diags")) (EBlock (DoLet false false (PVar "uses") (EApp (EVar "parameterUses") (EVar "decls"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "helpAt") (EVar "uses"))) (EVar "diags")))) (EVar "diags")))
(DTypeSig false "refusesAtBound" (TyFun (TyCon "TcDiag") (TyCon "Bool")))
(DFunDef false "refusesAtBound" ((PCon "TcDiag" (PCon "TAuthority") PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "refusesAtBound" ((PCon "TcDiag" (PCon "TEffectLeak") PWild PWild (PVar "msg") PWild PWild PWild)) (EApp (EVar "leakOfWholeHeldLabel") (EVar "msg")))
(DFunDef false "refusesAtBound" (PWild) (EVar "False"))
(DTypeSig false "leakOfWholeHeldLabel" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "leakOfWholeHeldLabel" ((PVar "msg")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "> where only <"))) (EVar "msg")) (arm (PList (PVar "before") (PVar "after")) () (EMatch (ETuple (EApp (EApp (EVar "stripPrefix") (ELit (LString "performs <"))) (EVar "before")) (EApp (EApp (EVar "split") (ELit (LString "> is allowed"))) (EVar "after"))) (arm (PTuple (PCon "Some" (PVar "performed")) (PCons (PVar "allowed") PWild)) () (EBlock (DoLet false false (PVar "held") (EApp (EApp (EMethodRef "map") (EVar "labelOf")) (EApp (EApp (EVar "split") (ELit (LString ", "))) (EVar "allowed")))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "atom")) (EBinOp "&&" (EApp (EVar "isBareLabel") (EVar "atom")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "atom")))) (EVar "held"))))) (EApp (EApp (EVar "split") (ELit (LString ", "))) (EVar "performed")))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isBareLabel" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBareLabel" ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "atom")))) (EListLit (ELit (LString " ")) (ELit (LString "\"")) (ELit (LString "{")) (ELit (LString "}"))))))
(DTypeSig false "labelOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "labelOf" ((PVar "atom")) (EApp (EApp (EVar "optionOr") (EVar "atom")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "atom")))))
(DTypeSig false "helpAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "helpAt" ((PVar "uses") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "spanKey") (EVar "loc"))) (EVar "uses")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "refusesAtBound") (EVar "d")))) (EBlock (DoLet false false (PVar "hint") (EApp (EVar "parameterHelp") (EVar "name"))) (DoLet false false (PVar "both") (EMatch (EVar "help") (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "hint")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "both"))) (EVar "fix")) (EVar "behind"))))) (arm PWild () (EVar "d"))))
(DFunDef false "helpAt" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "parameterHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parameterHelp" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a lambda parameter with no type written, so its type comes from how it is used and from what it is given; write the type at the binder, as `("))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : T) =>`"))))
(DData Private "Found" () ((variant "Found" (ConNamed (field "fdParams" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fdAnnotated" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "fdUses" (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))))))) ())
(DTypeSig false "parameterUses" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "parameterUses" ((PVar "decls")) (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EVar "body"))) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls"))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EMethodRef "fold") (EVar "visit")) (ERecordCreate "Found" ((fa "fdParams" (EVar "omEmpty")) (fa "fdAnnotated" (EVar "omEmpty")) (fa "fdUses" (EListLit))))) (EVar "bodies"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "loc") (PVar "binder"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "binder")) (EFieldAccess (EVar "found") "fdParams")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "omLookup") (EVar "binder")) (EFieldAccess (EVar "found") "fdAnnotated"))))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "spanKey") (EVar "loc"))) (EVar "name")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "found") "fdUses")))))
(DTypeSig false "visit" (TyFun (TyCon "Found") (TyFun (TyCon "Expr") (TyCon "Found"))))
(DFunDef false "visit" ((PVar "found") (PVar "e")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "visit")) (EApp (EApp (EVar "note") (EVar "found")) (EVar "e"))) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "note" (TyFun (TyCon "Found") (TyFun (TyCon "Expr") (TyCon "Found"))))
(DFunDef false "note" ((PVar "found") (PCon "ELoc" (PVar "loc") (PCon "ELam" (PVar "ps") PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "writtenLoc") (EVar "loc"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteParam")) (EVar "found")) (EVar "ps")) (EVar "found")))
(DFunDef false "note" ((PVar "found") (PCon "ELoc" (PVar "loc") (PCon "ERef" PWild (PCon "Local" (PVar "b"))))) (EVariantUpdate "Found" (EVar "found") ((fa "fdUses" (EBinOp "::" (ETuple (EVar "loc") (EApp (EVar "localBinding") (EVar "b"))) (EFieldAccess (EVar "found") "fdUses"))))))
(DFunDef false "note" ((PVar "found") (PCon "EAnnot" (PVar "inner") PWild)) (EMatch (EApp (EVar "stripLocE") (EVar "inner")) (arm (PCon "ERef" PWild (PCon "Local" (PVar "b"))) () (EVariantUpdate "Found" (EVar "found") ((fa "fdAnnotated" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (ELit LUnit)) (EFieldAccess (EVar "found") "fdAnnotated")))))) (arm PWild () (EVar "found"))))
(DFunDef false "note" ((PVar "found") PWild) (EVar "found"))
(DTypeSig false "noteParam" (TyFun (TyCon "Found") (TyFun (TyCon "Pat") (TyCon "Found"))))
(DFunDef false "noteParam" ((PVar "found") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "noteParam") (EVar "found")) (EVar "p")))
(DFunDef false "noteParam" ((PVar "found") (PCon "PVar" (PVar "name") (PVar "loc") (PVar "b"))) (EIf (EApp (EVar "isSome") (EApp (EVar "writtenLoc") (EVar "loc"))) (EVariantUpdate "Found" (EVar "found") ((fa "fdParams" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "name")) (EFieldAccess (EVar "found") "fdParams"))))) (EVar "found")))
(DFunDef false "noteParam" ((PVar "found") PWild) (EVar "found"))
(DTypeSig false "spanKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "spanKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endLine")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endCol")))) (ELit (LString ""))))
