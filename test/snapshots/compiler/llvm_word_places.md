# META
source_lines=129
stages=DESUGAR,MARK
# SOURCE
-- Where the arguments of a native (tailcc) function travel. None is passed on the
-- stack.
--
-- LLVM's code for a tailcc tail call that involves stack arguments is not
-- dependable. clang 22 for x86-64 takes every `musttail` one for a call whose stack
-- arguments are already in place: it never writes them, and the callee pops a
-- different amount than the caller's caller pushed. Around such a call several
-- versions also adjust the stack wrongly where a function has an exit that needs no
-- frame, and AArch64 where a caller reloads a spilled value.
--
-- x86-64 passes six integer arguments and eight `double`s in registers, AArch64
-- eight of each. So a word past the sixth travels as a `double` of the same bits,
-- and what the registers cannot hold travels in a heap cell, whose word takes the
-- sixth integer register. Both halves of the rule are here: the define and each
-- call of it must place the same types alike.

import backend.llvm_symbols.{LlvmParam(..)}
import list.{zip}

public export data WordPlace =
  | OwnRegister  -- the register LLVM gives the argument's own type
  | FloatRegister  -- an `i64` in a floating-point register
  | SpillCell Int  -- the field of the spill cell, from 1: the header is at 0
  deriving (Eq, Debug)

-- The registers still free, and the next field of the spill cell. A type that can
-- only travel in its own kind of register has its share set aside: `narrows` are the
-- integer registers kept for integers other than `i64`, `doubles` the
-- floating-point ones kept for `double`s.
data Free = Free {
  words : Int,
  narrows : Int,
  moved : Int,
  doubles : Int,
  field : Int,
}

integerRegisters : Int
integerRegisters = 6

floatRegisters : Int
floatRegisters = 8

-- The place of each argument of the LLVM types [types].
export
placeWords : List String -> List WordPlace
placeWords types =
  let places = placeWithin integerRegisters types
  if spills places then placeWithin (integerRegisters - 1) types else places

-- Whether a call with these places passes a spill cell, as its last argument.
export
spills : List WordPlace -> Bool
spills = any inCell
  where
    inCell (SpillCell _) = True
    inCell _ = False

placeWithin : Int -> List String -> List WordPlace
placeWithin integers types =
  let doubles = min floatRegisters (count (== "double") types)
  let narrows = min integers (count isNarrow types)
  placeEach
    Free {
      words = integers - narrows,
      narrows = narrows,
      moved = floatRegisters - doubles,
      doubles = doubles,
      field = 1,
    }
    types

isNarrow : String -> Bool
isNarrow ty = ty /= "double" && ty /= "i64"

placeEach : Free -> List String -> List WordPlace
placeEach _ [] = []
placeEach free (ty :: rest)
  | ty == "double" && free.doubles > 0 =
    OwnRegister :: placeEach { free | doubles = free.doubles - 1 } rest
  | isNarrow ty && free.narrows > 0 =
    OwnRegister :: placeEach { free | narrows = free.narrows - 1 } rest
  | ty == "i64" && free.words > 0 =
    OwnRegister :: placeEach { free | words = free.words - 1 } rest
  | ty == "i64" && free.moved > 0 =
    FloatRegister :: placeEach { free | moved = free.moved - 1 } rest
  | otherwise =
    SpillCell free.field :: placeEach { free | field = free.field + 1 } rest

-- The parameters a define of [params] is written with, and the lines its entry
-- block starts with, which give each parameter's name its own value again. A moved
-- word goes through memory and not through a bitcast: at -O0 LLVM looks past a
-- bitcast of a double when it forms an address, and then uses the number of the
-- floating-point register for an integer one.
export
placedParams : List LlvmParam -> (List LlvmParam, List String)
placedParams params =
  let places = placeWords (map ((LlvmParam ty _) => ty) params)
  let placed = map placedParam (zip params places)
  let kept = flatMap fst placed
  let restored = flatMap snd placed
  if spills places then
    (
      kept ++ [LlvmParam "i64" spillName],
      "  \{spillName}.at = inttoptr i64 \{spillName} to ptr" :: restored,
    )
  else
    (kept, restored)

placedParam : (LlvmParam, WordPlace) -> (List LlvmParam, List String)
placedParam (param, OwnRegister) = ([param], [])
placedParam (LlvmParam ty name, FloatRegister) = (
  [LlvmParam "double" "\{name}.moved"],
  [
    "  \{name}.at = alloca double",
    "  store double \{name}.moved, ptr \{name}.at",
    "  \{name} = load \{ty}, ptr \{name}.at",
  ],
)
placedParam (LlvmParam ty name, SpillCell field) = (
  [],
  [
    "  \{name}.at = getelementptr i64, ptr \{spillName}.at, i64 \{intToString field}",
    "  \{name} = load \{ty}, ptr \{name}.at",
  ],
)

spillName : String
spillName = "%spilled"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmParam" true))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DData Public "WordPlace" () ((variant "OwnRegister" (ConPos)) (variant "FloatRegister" (ConPos)) (variant "SpillCell" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "WordPlace")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnRegister") (PCon "OwnRegister")) () (EVar "True")) (arm (PTuple (PCon "FloatRegister") (PCon "FloatRegister")) () (EVar "True")) (arm (PTuple (PCon "SpillCell" (PVar "$der$a0")) (PCon "SpillCell" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WordPlace")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnRegister") () (ELit (LString "OwnRegister"))) (arm (PCon "FloatRegister") () (ELit (LString "FloatRegister"))) (arm (PCon "SpillCell" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SpillCell ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "Free" () ((variant "Free" (ConNamed (field "words" (TyCon "Int")) (field "narrows" (TyCon "Int")) (field "moved" (TyCon "Int")) (field "doubles" (TyCon "Int")) (field "field" (TyCon "Int"))))) ())
(DTypeSig false "integerRegisters" (TyCon "Int"))
(DFunDef false "integerRegisters" () (ELit (LInt 6)))
(DTypeSig false "floatRegisters" (TyCon "Int"))
(DFunDef false "floatRegisters" () (ELit (LInt 8)))
(DTypeSig true "placeWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WordPlace"))))
(DFunDef false "placeWords" ((PVar "types")) (EBlock (DoLet false false (PVar "places") (EApp (EApp (EVar "placeWithin") (EVar "integerRegisters")) (EVar "types"))) (DoExpr (EIf (EApp (EVar "spills") (EVar "places")) (EApp (EApp (EVar "placeWithin") (EBinOp "-" (EVar "integerRegisters") (ELit (LInt 1)))) (EVar "types")) (EVar "places")))))
(DTypeSig true "spills" (TyFun (TyApp (TyCon "List") (TyCon "WordPlace")) (TyCon "Bool")))
(DFunDef false "spills" () (ELetGroup ((lgb "inCell" (clause ((PCon "SpillCell" PWild)) (EVar "True")) (clause (PWild) (EVar "False")))) (EApp (EVar "any") (EVar "inCell"))))
(DTypeSig false "placeWithin" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WordPlace")))))
(DFunDef false "placeWithin" ((PVar "integers") (PVar "types")) (EBlock (DoLet false false (PVar "doubles") (EApp (EApp (EVar "min") (EVar "floatRegisters")) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "double"))))) (EVar "types")))) (DoLet false false (PVar "narrows") (EApp (EApp (EVar "min") (EVar "integers")) (EApp (EApp (EVar "count") (EVar "isNarrow")) (EVar "types")))) (DoExpr (EApp (EApp (EVar "placeEach") (ERecordCreate "Free" ((fa "words" (EBinOp "-" (EVar "integers") (EVar "narrows"))) (fa "narrows" (EVar "narrows")) (fa "moved" (EBinOp "-" (EVar "floatRegisters") (EVar "doubles"))) (fa "doubles" (EVar "doubles")) (fa "field" (ELit (LInt 1)))))) (EVar "types")))))
(DTypeSig false "isNarrow" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNarrow" ((PVar "ty")) (EBinOp "&&" (EBinOp "/=" (EVar "ty") (ELit (LString "double"))) (EBinOp "/=" (EVar "ty") (ELit (LString "i64")))))
(DTypeSig false "placeEach" (TyFun (TyCon "Free") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WordPlace")))))
(DFunDef false "placeEach" (PWild (PList)) (EListLit))
(DFunDef false "placeEach" ((PVar "free") (PCons (PVar "ty") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ty") (ELit (LString "double"))) (EBinOp ">" (EFieldAccess (EVar "free") "doubles") (ELit (LInt 0)))) (EBinOp "::" (EVar "OwnRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "doubles" (EBinOp "-" (EFieldAccess (EVar "free") "doubles") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "isNarrow") (EVar "ty")) (EBinOp ">" (EFieldAccess (EVar "free") "narrows") (ELit (LInt 0)))) (EBinOp "::" (EVar "OwnRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "narrows" (EBinOp "-" (EFieldAccess (EVar "free") "narrows") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ty") (ELit (LString "i64"))) (EBinOp ">" (EFieldAccess (EVar "free") "words") (ELit (LInt 0)))) (EBinOp "::" (EVar "OwnRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "words" (EBinOp "-" (EFieldAccess (EVar "free") "words") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ty") (ELit (LString "i64"))) (EBinOp ">" (EFieldAccess (EVar "free") "moved") (ELit (LInt 0)))) (EBinOp "::" (EVar "FloatRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "moved" (EBinOp "-" (EFieldAccess (EVar "free") "moved") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "SpillCell") (EFieldAccess (EVar "free") "field")) (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "field" (EBinOp "+" (EFieldAccess (EVar "free") "field") (ELit (LInt 1))))))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig true "placedParams" (TyFun (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyTuple (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedParams" ((PVar "params")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "placeWords") (EApp (EApp (EVar "map") (ELam ((PCon "LlvmParam" (PVar "ty") PWild)) (EVar "ty"))) (EVar "params")))) (DoLet false false (PVar "placed") (EApp (EApp (EVar "map") (EVar "placedParam")) (EApp (EApp (EVar "zip") (EVar "params")) (EVar "places")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "flatMap") (EVar "fst")) (EVar "placed"))) (DoLet false false (PVar "restored") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "placed"))) (DoExpr (EIf (EApp (EVar "spills") (EVar "places")) (ETuple (EBinOp "++" (EVar "kept") (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "spillName")))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "spillName"))) (ELit (LString ".at = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "spillName"))) (ELit (LString " to ptr"))) (EVar "restored"))) (ETuple (EVar "kept") (EVar "restored"))))))
(DTypeSig false "placedParam" (TyFun (TyTuple (TyCon "LlvmParam") (TyCon "WordPlace")) (TyTuple (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedParam" ((PTuple (PVar "param") (PCon "OwnRegister"))) (ETuple (EListLit (EVar "param")) (EListLit)))
(DFunDef false "placedParam" ((PTuple (PCon "LlvmParam" (PVar "ty") (PVar "name")) (PCon "FloatRegister"))) (ETuple (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "double"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".moved"))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at = alloca double"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store double ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".moved, ptr "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at"))))))
(DFunDef false "placedParam" ((PTuple (PCon "LlvmParam" (PVar "ty") (PVar "name")) (PCon "SpillCell" (PVar "field")))) (ETuple (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at = getelementptr i64, ptr "))) (EApp (EVar "$core.display") (EVar "spillName"))) (ELit (LString ".at, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "field")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at"))))))
(DTypeSig false "spillName" (TyCon "String"))
(DFunDef false "spillName" () (ELit (LString "%spilled")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmParam" true))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DData Public "WordPlace" () ((variant "OwnRegister" (ConPos)) (variant "FloatRegister" (ConPos)) (variant "SpillCell" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "WordPlace")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnRegister") (PCon "OwnRegister")) () (EVar "True")) (arm (PTuple (PCon "FloatRegister") (PCon "FloatRegister")) () (EVar "True")) (arm (PTuple (PCon "SpillCell" (PVar "$der$a0")) (PCon "SpillCell" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WordPlace")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnRegister") () (ELit (LString "OwnRegister"))) (arm (PCon "FloatRegister") () (ELit (LString "FloatRegister"))) (arm (PCon "SpillCell" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SpillCell ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "Free" () ((variant "Free" (ConNamed (field "words" (TyCon "Int")) (field "narrows" (TyCon "Int")) (field "moved" (TyCon "Int")) (field "doubles" (TyCon "Int")) (field "field" (TyCon "Int"))))) ())
(DTypeSig false "integerRegisters" (TyCon "Int"))
(DFunDef false "integerRegisters" () (ELit (LInt 6)))
(DTypeSig false "floatRegisters" (TyCon "Int"))
(DFunDef false "floatRegisters" () (ELit (LInt 8)))
(DTypeSig true "placeWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WordPlace"))))
(DFunDef false "placeWords" ((PVar "types")) (EBlock (DoLet false false (PVar "places") (EApp (EApp (EVar "placeWithin") (EVar "integerRegisters")) (EVar "types"))) (DoExpr (EIf (EApp (EVar "spills") (EVar "places")) (EApp (EApp (EVar "placeWithin") (EBinOp "-" (EVar "integerRegisters") (ELit (LInt 1)))) (EVar "types")) (EVar "places")))))
(DTypeSig true "spills" (TyFun (TyApp (TyCon "List") (TyCon "WordPlace")) (TyCon "Bool")))
(DFunDef false "spills" () (ELetGroup ((lgb "inCell" (clause ((PCon "SpillCell" PWild)) (EVar "True")) (clause (PWild) (EVar "False")))) (EApp (EDictApp "any") (EVar "inCell"))))
(DTypeSig false "placeWithin" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WordPlace")))))
(DFunDef false "placeWithin" ((PVar "integers") (PVar "types")) (EBlock (DoLet false false (PVar "doubles") (EApp (EApp (EMethodRef "min") (EVar "floatRegisters")) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "double"))))) (EVar "types")))) (DoLet false false (PVar "narrows") (EApp (EApp (EMethodRef "min") (EVar "integers")) (EApp (EApp (EDictApp "count") (EVar "isNarrow")) (EVar "types")))) (DoExpr (EApp (EApp (EVar "placeEach") (ERecordCreate "Free" ((fa "words" (EBinOp "-" (EVar "integers") (EVar "narrows"))) (fa "narrows" (EVar "narrows")) (fa "moved" (EBinOp "-" (EVar "floatRegisters") (EVar "doubles"))) (fa "doubles" (EVar "doubles")) (fa "field" (ELit (LInt 1)))))) (EVar "types")))))
(DTypeSig false "isNarrow" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNarrow" ((PVar "ty")) (EBinOp "&&" (EBinOp "/=" (EVar "ty") (ELit (LString "double"))) (EBinOp "/=" (EVar "ty") (ELit (LString "i64")))))
(DTypeSig false "placeEach" (TyFun (TyCon "Free") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WordPlace")))))
(DFunDef false "placeEach" (PWild (PList)) (EListLit))
(DFunDef false "placeEach" ((PVar "free") (PCons (PVar "ty") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ty") (ELit (LString "double"))) (EBinOp ">" (EFieldAccess (EVar "free") "doubles") (ELit (LInt 0)))) (EBinOp "::" (EVar "OwnRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "doubles" (EBinOp "-" (EFieldAccess (EVar "free") "doubles") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "isNarrow") (EVar "ty")) (EBinOp ">" (EFieldAccess (EVar "free") "narrows") (ELit (LInt 0)))) (EBinOp "::" (EVar "OwnRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "narrows" (EBinOp "-" (EFieldAccess (EVar "free") "narrows") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ty") (ELit (LString "i64"))) (EBinOp ">" (EFieldAccess (EVar "free") "words") (ELit (LInt 0)))) (EBinOp "::" (EVar "OwnRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "words" (EBinOp "-" (EFieldAccess (EVar "free") "words") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ty") (ELit (LString "i64"))) (EBinOp ">" (EFieldAccess (EVar "free") "moved") (ELit (LInt 0)))) (EBinOp "::" (EVar "FloatRegister") (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "moved" (EBinOp "-" (EFieldAccess (EVar "free") "moved") (ELit (LInt 1))))))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "SpillCell") (EFieldAccess (EVar "free") "field")) (EApp (EApp (EVar "placeEach") (ERecordUpdate (EVar "free") ((fa "field" (EBinOp "+" (EFieldAccess (EVar "free") "field") (ELit (LInt 1))))))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig true "placedParams" (TyFun (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyTuple (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedParams" ((PVar "params")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "placeWords") (EApp (EApp (EMethodRef "map") (ELam ((PCon "LlvmParam" (PVar "ty") PWild)) (EVar "ty"))) (EVar "params")))) (DoLet false false (PVar "placed") (EApp (EApp (EMethodRef "map") (EVar "placedParam")) (EApp (EApp (EVar "zip") (EVar "params")) (EVar "places")))) (DoLet false false (PVar "kept") (EApp (EApp (EDictApp "flatMap") (EVar "fst")) (EVar "placed"))) (DoLet false false (PVar "restored") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "placed"))) (DoExpr (EIf (EApp (EVar "spills") (EVar "places")) (ETuple (EBinOp "++" (EVar "kept") (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "spillName")))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "spillName"))) (ELit (LString ".at = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "spillName"))) (ELit (LString " to ptr"))) (EVar "restored"))) (ETuple (EVar "kept") (EVar "restored"))))))
(DTypeSig false "placedParam" (TyFun (TyTuple (TyCon "LlvmParam") (TyCon "WordPlace")) (TyTuple (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "placedParam" ((PTuple (PVar "param") (PCon "OwnRegister"))) (ETuple (EListLit (EVar "param")) (EListLit)))
(DFunDef false "placedParam" ((PTuple (PCon "LlvmParam" (PVar "ty") (PVar "name")) (PCon "FloatRegister"))) (ETuple (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "double"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".moved"))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at = alloca double"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store double ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".moved, ptr "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at"))))))
(DFunDef false "placedParam" ((PTuple (PCon "LlvmParam" (PVar "ty") (PVar "name")) (PCon "SpillCell" (PVar "field")))) (ETuple (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at = getelementptr i64, ptr "))) (EApp (EVar "$core.display") (EVar "spillName"))) (ELit (LString ".at, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "field")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".at"))))))
(DTypeSig false "spillName" (TyCon "String"))
(DFunDef false "spillName" () (ELit (LString "%spilled")))
