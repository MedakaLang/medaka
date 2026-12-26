# META
source_lines=141
stages=DESUGAR,MARK
# SOURCE
import list.{sort, unique}
import support.util.{isNonEmptyL}

-- The closure cells of a WasmGC module: their types, by parameter count, and which of
-- them, and which parts of the runtime that applies them, a module needs.

-- The function type of a slot wrapper taking [n] values: a method table's slot
-- holds a function of `1 + method-level dictionaries + declared values`
-- parameters, all `(ref eq)`.
export
slotTypeName : Int -> String
slotTypeName n = "slot" ++ intToString n

-- A closure of at most this many parameters takes them as operands and is a cell of
-- its own type, `$clos1` to `$clos4`: one type test tells its arity and gives a typed
-- reference to its code.  Any other closure is a `$closn`, which takes an argument
-- array and holds its arity.  All are `$clos` cells: an arity, then the captures.
export
directArityMax : Int
directArityMax = 4

export
isDirectArity : Int -> Bool
isDirectArity arity = arity >= 1 && arity <= directArityMax

-- the closure cell type of [arity] parameters
export
closTypeName : Int -> String
closTypeName arity =
  if isDirectArity arity then "clos" ++ intToString arity else "closn"

directArities : List Int
directArities = [1..=directArityMax]

-- The parameter counts of the closures a module makes, and the operand counts it
-- applies closures to: through `$mdk_apN`, or through `$__mdk_apply` in an array.
public export data ClosureUse = ClosureUse {
  made : List Int,
  applied : List Int,
  packed : List Int,
}

export
noClosureUse : ClosureUse
noClosureUse = ClosureUse { made = [], applied = [], packed = [] }

-- a use of every form the closure runtime has
export
everyClosureUse : ClosureUse
everyClosureUse = ClosureUse {
  made = [1..=directArityMax + 2],
  applied = directArities,
  packed = [directArityMax + 1],
}

reachCountMax : Int
reachCountMax = 16

-- Every closure a module can hold and every application it can make: those of its own
-- code, and what a partial application (fewer operands than parameters) or a surplus
-- (more) leaves.
public export data ClosureReach = ClosureReach {
  -- parameter counts, ascending
  closures : List Int,
  -- operand counts, ascending
  applied : List Int,
  use : ClosureUse,
}

--
-- The closure of the two sets costs about the cube of the largest count, so past
-- `reachCountMax` a module is taken to reach every form.
export
closureReach : ClosureUse -> ClosureReach
closureReach use = if any (> reachCountMax) (use.made ++ use.applied ++ use.packed) then closureReach everyClosureUse else go (ascending use.made) (ascending (use.applied ++ use.packed))
  where
    go closures applied =
      let left = excesses closures applied
      let surplus = excesses applied closures
      let closures2 = ascending (closures ++ left)
      let applied2 = ascending (applied ++ surplus)
      if length closures2 == length closures
        && length applied2 == length applied then
        ClosureReach { closures = closures, applied = applied, use = use }
      else
        go closures2 applied2

-- [counts] in ascending order, each once
export
ascending : List Int -> List Int
ascending counts = unique (sort counts)

-- by how much a count of [xs] exceeds a smaller one of [ys]
excesses : List Int -> List Int -> List Int
excesses xs ys = flatMap (x => map (x - _) (filter (< x) ys)) xs

-- the parameter counts a partial application is left with, ascending
export
partialCounts : ClosureReach -> List Int
partialCounts reach = ascending (excesses reach.closures reach.applied)

-- whether an application of [n] operands meets only closures of [n] parameters
export
alwaysExact : ClosureReach -> Int -> Bool
alwaysExact reach n = all (== n) reach.closures

-- The parameter counts to declare a cell for: an application that is always exact
-- names its cell even where no closure is made.
export
closureCells : ClosureReach -> List Int
closureCells reach =
  ascending (reach.closures ++ filter (alwaysExact reach) reach.use.applied)

-- whether some application goes through an argument array
export
appliesArray : ClosureReach -> Bool
appliesArray reach =
  isNonEmptyL reach.use.packed
    || any (n => not (alwaysExact reach n)) reach.use.applied

-- the names of the partial application codes `closApplyLines` writes
export
partialCodes : ClosureReach -> List String
partialCodes reach =
  unique
    (map
      (n => if isDirectArity n then "mdk_pap\{n}" else "mdk_pap")
      (partialCounts reach))

-- the function type of the code of a closure of [n] parameters
export
codeTypeName : Int -> String
codeTypeName n = if isDirectArity n then slotTypeName (n + 1) else "codety"

-- the types a module with the closures [reach] declares for them past `$argarr`
-- and `$clos`, once each
export
closureTypes : ClosureReach -> List String
closureTypes reach =
  let cells = closureCells reach
  unique (map closTypeName cells ++ map codeTypeName cells)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false))))
(DTypeSig true "slotTypeName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "slotTypeName" ((PVar "n")) (EBinOp "++" (ELit (LString "slot")) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig true "directArityMax" (TyCon "Int"))
(DFunDef false "directArityMax" () (ELit (LInt 4)))
(DTypeSig true "isDirectArity" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isDirectArity" ((PVar "arity")) (EBinOp "&&" (EBinOp ">=" (EVar "arity") (ELit (LInt 1))) (EBinOp "<=" (EVar "arity") (EVar "directArityMax"))))
(DTypeSig true "closTypeName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "closTypeName" ((PVar "arity")) (EIf (EApp (EVar "isDirectArity") (EVar "arity")) (EBinOp "++" (ELit (LString "clos")) (EApp (EVar "intToString") (EVar "arity"))) (ELit (LString "closn"))))
(DTypeSig false "directArities" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "directArities" () (ERangeList (ELit (LInt 1)) (EVar "directArityMax") true))
(DData Public "ClosureUse" () ((variant "ClosureUse" (ConNamed (field "made" (TyApp (TyCon "List") (TyCon "Int"))) (field "applied" (TyApp (TyCon "List") (TyCon "Int"))) (field "packed" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig true "noClosureUse" (TyCon "ClosureUse"))
(DFunDef false "noClosureUse" () (ERecordCreate "ClosureUse" ((fa "made" (EListLit)) (fa "applied" (EListLit)) (fa "packed" (EListLit)))))
(DTypeSig true "everyClosureUse" (TyCon "ClosureUse"))
(DFunDef false "everyClosureUse" () (ERecordCreate "ClosureUse" ((fa "made" (ERangeList (ELit (LInt 1)) (EBinOp "+" (EVar "directArityMax") (ELit (LInt 2))) true)) (fa "applied" (EVar "directArities")) (fa "packed" (EListLit (EBinOp "+" (EVar "directArityMax") (ELit (LInt 1))))))))
(DTypeSig false "reachCountMax" (TyCon "Int"))
(DFunDef false "reachCountMax" () (ELit (LInt 16)))
(DData Public "ClosureReach" () ((variant "ClosureReach" (ConNamed (field "closures" (TyApp (TyCon "List") (TyCon "Int"))) (field "applied" (TyApp (TyCon "List") (TyCon "Int"))) (field "use" (TyCon "ClosureUse"))))) ())
(DTypeSig true "closureReach" (TyFun (TyCon "ClosureUse") (TyCon "ClosureReach")))
(DFunDef false "closureReach" ((PVar "use")) (ELetGroup ((lgb "go" (clause ((PVar "closures") (PVar "applied")) (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "excesses") (EVar "closures")) (EVar "applied"))) (DoLet false false (PVar "surplus") (EApp (EApp (EVar "excesses") (EVar "applied")) (EVar "closures"))) (DoLet false false (PVar "closures2") (EApp (EVar "ascending") (EBinOp "++" (EVar "closures") (EVar "left")))) (DoLet false false (PVar "applied2") (EApp (EVar "ascending") (EBinOp "++" (EVar "applied") (EVar "surplus")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "closures2")) (EApp (EVar "length") (EVar "closures"))) (EBinOp "==" (EApp (EVar "length") (EVar "applied2")) (EApp (EVar "length") (EVar "applied")))) (ERecordCreate "ClosureReach" ((fa "closures" (EVar "closures")) (fa "applied" (EVar "applied")) (fa "use" (EVar "use")))) (EApp (EApp (EVar "go") (EVar "closures2")) (EVar "applied2")))))))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "reachCountMax")))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "use") "made") (EFieldAccess (EVar "use") "applied")) (EFieldAccess (EVar "use") "packed"))) (EApp (EVar "closureReach") (EVar "everyClosureUse")) (EApp (EApp (EVar "go") (EApp (EVar "ascending") (EFieldAccess (EVar "use") "made"))) (EApp (EVar "ascending") (EBinOp "++" (EFieldAccess (EVar "use") "applied") (EFieldAccess (EVar "use") "packed")))))))
(DTypeSig true "ascending" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "ascending" ((PVar "counts")) (EApp (EVar "unique") (EApp (EVar "sort") (EVar "counts"))))
(DTypeSig false "excesses" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "excesses" ((PVar "xs") (PVar "ys")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "-" (EVar "x") (EVar "$sec$s")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EVar "ys"))))) (EVar "xs")))
(DTypeSig true "partialCounts" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "partialCounts" ((PVar "reach")) (EApp (EVar "ascending") (EApp (EApp (EVar "excesses") (EFieldAccess (EVar "reach") "closures")) (EFieldAccess (EVar "reach") "applied"))))
(DTypeSig true "alwaysExact" (TyFun (TyCon "ClosureReach") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "alwaysExact" ((PVar "reach") (PVar "n")) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "reach") "closures")))
(DTypeSig true "closureCells" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "closureCells" ((PVar "reach")) (EApp (EVar "ascending") (EBinOp "++" (EFieldAccess (EVar "reach") "closures") (EApp (EApp (EVar "filter") (EApp (EVar "alwaysExact") (EVar "reach"))) (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied")))))
(DTypeSig true "appliesArray" (TyFun (TyCon "ClosureReach") (TyCon "Bool")))
(DFunDef false "appliesArray" ((PVar "reach")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "reach") "use") "packed")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "alwaysExact") (EVar "reach")) (EVar "n"))))) (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))))
(DTypeSig true "partialCodes" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "partialCodes" ((PVar "reach")) (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isDirectArity") (EVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_pap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (ELit (LString "mdk_pap"))))) (EApp (EVar "partialCounts") (EVar "reach")))))
(DTypeSig true "codeTypeName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeTypeName" ((PVar "n")) (EIf (EApp (EVar "isDirectArity") (EVar "n")) (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (ELit (LString "codety"))))
(DTypeSig true "closureTypes" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closureTypes" ((PVar "reach")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "closureCells") (EVar "reach"))) (DoExpr (EApp (EVar "unique") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "closTypeName")) (EVar "cells")) (EApp (EApp (EVar "map") (EVar "codeTypeName")) (EVar "cells")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false))))
(DTypeSig true "slotTypeName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "slotTypeName" ((PVar "n")) (EBinOp "++" (ELit (LString "slot")) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig true "directArityMax" (TyCon "Int"))
(DFunDef false "directArityMax" () (ELit (LInt 4)))
(DTypeSig true "isDirectArity" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isDirectArity" ((PVar "arity")) (EBinOp "&&" (EBinOp ">=" (EVar "arity") (ELit (LInt 1))) (EBinOp "<=" (EVar "arity") (EVar "directArityMax"))))
(DTypeSig true "closTypeName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "closTypeName" ((PVar "arity")) (EIf (EApp (EVar "isDirectArity") (EVar "arity")) (EBinOp "++" (ELit (LString "clos")) (EApp (EVar "intToString") (EVar "arity"))) (ELit (LString "closn"))))
(DTypeSig false "directArities" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "directArities" () (ERangeList (ELit (LInt 1)) (EVar "directArityMax") true))
(DData Public "ClosureUse" () ((variant "ClosureUse" (ConNamed (field "made" (TyApp (TyCon "List") (TyCon "Int"))) (field "applied" (TyApp (TyCon "List") (TyCon "Int"))) (field "packed" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig true "noClosureUse" (TyCon "ClosureUse"))
(DFunDef false "noClosureUse" () (ERecordCreate "ClosureUse" ((fa "made" (EListLit)) (fa "applied" (EListLit)) (fa "packed" (EListLit)))))
(DTypeSig true "everyClosureUse" (TyCon "ClosureUse"))
(DFunDef false "everyClosureUse" () (ERecordCreate "ClosureUse" ((fa "made" (ERangeList (ELit (LInt 1)) (EBinOp "+" (EVar "directArityMax") (ELit (LInt 2))) true)) (fa "applied" (EVar "directArities")) (fa "packed" (EListLit (EBinOp "+" (EVar "directArityMax") (ELit (LInt 1))))))))
(DTypeSig false "reachCountMax" (TyCon "Int"))
(DFunDef false "reachCountMax" () (ELit (LInt 16)))
(DData Public "ClosureReach" () ((variant "ClosureReach" (ConNamed (field "closures" (TyApp (TyCon "List") (TyCon "Int"))) (field "applied" (TyApp (TyCon "List") (TyCon "Int"))) (field "use" (TyCon "ClosureUse"))))) ())
(DTypeSig true "closureReach" (TyFun (TyCon "ClosureUse") (TyCon "ClosureReach")))
(DFunDef false "closureReach" ((PVar "use")) (ELetGroup ((lgb "go" (clause ((PVar "closures") (PVar "applied")) (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "excesses") (EVar "closures")) (EVar "applied"))) (DoLet false false (PVar "surplus") (EApp (EApp (EVar "excesses") (EVar "applied")) (EVar "closures"))) (DoLet false false (PVar "closures2") (EApp (EVar "ascending") (EBinOp "++" (EVar "closures") (EVar "left")))) (DoLet false false (PVar "applied2") (EApp (EVar "ascending") (EBinOp "++" (EVar "applied") (EVar "surplus")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "closures2")) (EApp (EMethodRef "length") (EVar "closures"))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "applied2")) (EApp (EMethodRef "length") (EVar "applied")))) (ERecordCreate "ClosureReach" ((fa "closures" (EVar "closures")) (fa "applied" (EVar "applied")) (fa "use" (EVar "use")))) (EApp (EApp (EVar "go") (EVar "closures2")) (EVar "applied2")))))))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "reachCountMax")))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "use") "made") (EFieldAccess (EVar "use") "applied")) (EFieldAccess (EVar "use") "packed"))) (EApp (EVar "closureReach") (EVar "everyClosureUse")) (EApp (EApp (EVar "go") (EApp (EVar "ascending") (EFieldAccess (EVar "use") "made"))) (EApp (EVar "ascending") (EBinOp "++" (EFieldAccess (EVar "use") "applied") (EFieldAccess (EVar "use") "packed")))))))
(DTypeSig true "ascending" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "ascending" ((PVar "counts")) (EApp (EVar "unique") (EApp (EVar "sort") (EVar "counts"))))
(DTypeSig false "excesses" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "excesses" ((PVar "xs") (PVar "ys")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "-" (EVar "x") (EVar "$sec$s")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EVar "ys"))))) (EVar "xs")))
(DTypeSig true "partialCounts" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "partialCounts" ((PVar "reach")) (EApp (EVar "ascending") (EApp (EApp (EVar "excesses") (EFieldAccess (EVar "reach") "closures")) (EFieldAccess (EVar "reach") "applied"))))
(DTypeSig true "alwaysExact" (TyFun (TyCon "ClosureReach") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "alwaysExact" ((PVar "reach") (PVar "n")) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "reach") "closures")))
(DTypeSig true "closureCells" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "closureCells" ((PVar "reach")) (EApp (EVar "ascending") (EBinOp "++" (EFieldAccess (EVar "reach") "closures") (EApp (EApp (EMethodRef "filter") (EApp (EVar "alwaysExact") (EVar "reach"))) (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied")))))
(DTypeSig true "appliesArray" (TyFun (TyCon "ClosureReach") (TyCon "Bool")))
(DFunDef false "appliesArray" ((PVar "reach")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "reach") "use") "packed")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "alwaysExact") (EVar "reach")) (EVar "n"))))) (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))))
(DTypeSig true "partialCodes" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "partialCodes" ((PVar "reach")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isDirectArity") (EVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_pap")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (ELit (LString "mdk_pap"))))) (EApp (EVar "partialCounts") (EVar "reach")))))
(DTypeSig true "codeTypeName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeTypeName" ((PVar "n")) (EIf (EApp (EVar "isDirectArity") (EVar "n")) (EApp (EVar "slotTypeName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (ELit (LString "codety"))))
(DTypeSig true "closureTypes" (TyFun (TyCon "ClosureReach") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closureTypes" ((PVar "reach")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "closureCells") (EVar "reach"))) (DoExpr (EApp (EVar "unique") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "closTypeName")) (EVar "cells")) (EApp (EApp (EMethodRef "map") (EVar "codeTypeName")) (EVar "cells")))))))
