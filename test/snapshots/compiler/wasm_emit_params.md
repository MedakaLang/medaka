# META
source_lines=163
stages=DESUGAR,MARK
# SOURCE
-- The parameters of an emitted function, and the calling convention of a closure's
-- code: its opening line, its operands, and where it finds its parameters and captures.

import backend.wasm_symbol_names as WN
import backend.wasm_demand.{Env, isPlainParam}
import backend.wasm_demand as WD
import backend.wasm_closures as WC
import frontend.ast.{Pat(..)}
import list.{range}
import support.ordmap.{omInsert}
import support.util.{anyList, joinWith}
import backend.wasm_symbols.{WasmShape(..)}
import backend.wasm_emit_lines.{gname, indent, syntheticLocalName}

-- A closure's code takes the closure itself, then its parameters: one operand each up
-- to `WC.directArityMax` of them, past that an argument array.
codeTypeW : Int -> String
codeTypeW arity = WC.codeTypeName arity

-- the operands a call of a closure's code of [arity] parameters supplies
export
codeOperandsW : Int -> Int
codeOperandsW arity = if WC.isDirectArity arity then arity + 1 else 2

export
codeShapeW : Int -> WasmShape
codeShapeW arity = FuncOfType (codeTypeW arity) (codeOperandsW arity)

-- the opening line of the code function [name] of [arity] parameters
export
codeHeadW : String -> Int -> String
codeHeadW name arity =
  let params =
    if WC.isDirectArity arity then
      joinWith "" (map wParamDecl (synthWParams arity))
    else
      " (param \{syntheticLocalName WN.WAbiArgs 0} (ref $argarr))"
  "  (func \{name} (type $\{codeTypeW arity}) (param \{syntheticLocalName WN.WAbiSelf 0} (ref eq))\{params} (result (ref eq))"

-- What a code function of [arity] parameters declares and runs so that each
-- parameter is in its positional local: nothing where they arrive that way.
export
codeParamLocalsW : Int -> List String
codeParamLocalsW arity =
  if WC.isDirectArity arity then [] else map wParamLocal (synthWParams arity)

export
codeParamLoadsW : Int -> List String
codeParamLoadsW arity =
  if WC.isDirectArity arity then [] else flatMap argLoadPosition (range 0 arity)

-- A parameter: the source's own name, or a position where the clauses do not agree on
-- one.  A position is named by a prefix that `gname` escapes in a source name, so no
-- clause's binder shares a local with an argument that is still to be read.
-- lint-disable-next-line rule-clone-type
public export data WParam = WSource String | ParamPosition Int

export
synthWParams : Int -> List WParam
synthWParams n = map ParamPosition (range 0 n)

export
wParamId : WParam -> String
wParamId (WSource name) = gname name
wParamId (ParamPosition i) = WN.wasmName (WN.WSyntheticLocal WN.WPosition i)

export
sourceParams : List WParam -> List String
sourceParams [] = []
sourceParams ((WSource n) :: rest) = n :: sourceParams rest
sourceParams (_ :: rest) = sourceParams rest

export
wParamDecl : WParam -> String
wParamDecl p = " (param $" ++ wParamId p ++ " (ref eq))"

wParamLocal : WParam -> String
wParamLocal p = "(local $" ++ wParamId p ++ " (ref eq))"

export
synthParams : Int -> List String
synthParams n = map (i => "__wparg" ++ intToString i) (range 0 n)

export
zipPats : List Pat -> List WParam -> List (Pat, WParam)
zipPats (p :: ps) (a :: bs) = (p, a) :: zipPats ps bs
zipPats _ _ = []

export
allPlainParams : List Pat -> Bool
allPlainParams pats = not (anyList (p => not (isPlainParam p)) pats)

-- A `$codety` function [wrapper] that loads [arity] arguments out of its argument
-- array and makes the tail call [call] on them.
export
closWrapperLines : String -> String -> Int -> List String
closWrapperLines wrapper call arity =
  codeFuncLines
    wrapper
    arity
    (flatMap (closArgW arity) (range 0 arity) ++ [call])

-- the closure code function [name] of [arity] parameters with [body]
export
codeFuncLines : String -> Int -> List String -> List String
codeFuncLines name arity body = [codeHeadW name arity] ++ indent body ++ ["  )"]

-- argument [i] of a closure code function of [arity] parameters
export
closArgW : Int -> Int -> List String
closArgW arity i =
  if WC.isDirectArity arity then
    ["local.get $" ++ wParamId (ParamPosition i)]
  else
    [
      "local.get \{syntheticLocalName WN.WAbiArgs 0}",
      "i32.const " ++ intToString i,
      "array.get $argarr",
      "ref.as_non_null",
    ]

-- A closure's own cell of [arity] parameters in its typed local, for a body that
-- [reads] it: the local's declaration and the instructions that set it.
export
selfClosureW : Int -> Bool -> (List String, List String)
selfClosureW _ False = ([], [])
selfClosureW arity True =
  let cell = "(ref $\{WC.closTypeName arity})"
  (
    ["(local \{syntheticLocalName WN.WSelfClosure 0} \{cell})"],
    [
      "local.get \{syntheticLocalName WN.WAbiSelf 0}",
      "ref.cast \{cell}",
      "local.set \{syntheticLocalName WN.WSelfClosure 0}",
    ],
  )

-- load captured var i: $s.selfclosure.0.$env[i] → its local.
export
capLoadAt : Int -> (Int, String) -> List String
capLoadAt arity (i, c) = [
  "local.get \{syntheticLocalName WN.WSelfClosure 0}",
  "struct.get $\{WC.closTypeName arity} $env",
  "i32.const " ++ intToString i,
  "array.get $argarr",
  "ref.as_non_null",
  "local.set $" ++ gname c,
]

export
syntheticEnv : List String -> Int -> Env -> Env
syntheticEnv [] _ env = env
syntheticEnv (name :: rest) i env =
  syntheticEnv rest (i + 1) (omInsert name (WD.LocalSynthetic i) env)

argLoadPosition : Int -> List String
argLoadPosition i = [
  "local.get \{syntheticLocalName WN.WAbiArgs 0}",
  "i32.const " ++ intToString i,
  "array.get $argarr",
  "ref.as_non_null",
  "local.set $" ++ wParamId (ParamPosition i),
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "isPlainParam" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "joinWith" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false) (mem "syntheticLocalName" false))))
(DTypeSig false "codeTypeW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeTypeW" ((PVar "arity")) (EApp (EVar "WC.codeTypeName") (EVar "arity")))
(DTypeSig true "codeOperandsW" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "codeOperandsW" ((PVar "arity")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EBinOp "+" (EVar "arity") (ELit (LInt 1))) (ELit (LInt 2))))
(DTypeSig true "codeShapeW" (TyFun (TyCon "Int") (TyCon "WasmShape")))
(DFunDef false "codeShapeW" ((PVar "arity")) (EApp (EApp (EVar "FuncOfType") (EApp (EVar "codeTypeW") (EVar "arity"))) (EApp (EVar "codeOperandsW") (EVar "arity"))))
(DTypeSig true "codeHeadW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "codeHeadW" ((PVar "name") (PVar "arity")) (EBlock (DoLet false false (PVar "params") (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "wParamDecl")) (EApp (EVar "synthWParams") (EVar "arity")))) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiArgs")) (ELit (LInt 0))))) (ELit (LString " (ref $argarr))"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (type $"))) (EApp (EVar "$core.display") (EApp (EVar "codeTypeW") (EVar "arity")))) (ELit (LString ") (param "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiSelf")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString " (result (ref eq))"))))))
(DTypeSig true "codeParamLocalsW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "codeParamLocalsW" ((PVar "arity")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EListLit) (EApp (EApp (EVar "map") (EVar "wParamLocal")) (EApp (EVar "synthWParams") (EVar "arity")))))
(DTypeSig true "codeParamLoadsW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "codeParamLoadsW" ((PVar "arity")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EListLit) (EApp (EApp (EVar "flatMap") (EVar "argLoadPosition")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "arity")))))
(DData Public "WParam" () ((variant "WSource" (ConPos (TyCon "String"))) (variant "ParamPosition" (ConPos (TyCon "Int")))) ())
(DTypeSig true "synthWParams" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WParam"))))
(DFunDef false "synthWParams" ((PVar "n")) (EApp (EApp (EVar "map") (EVar "ParamPosition")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "n"))))
(DTypeSig true "wParamId" (TyFun (TyCon "WParam") (TyCon "String")))
(DFunDef false "wParamId" ((PCon "WSource" (PVar "name"))) (EApp (EVar "gname") (EVar "name")))
(DFunDef false "wParamId" ((PCon "ParamPosition" (PVar "i"))) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "WN.WPosition")) (EVar "i"))))
(DTypeSig true "sourceParams" (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sourceParams" ((PList)) (EListLit))
(DFunDef false "sourceParams" ((PCons (PCon "WSource" (PVar "n")) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "sourceParams") (EVar "rest"))))
(DFunDef false "sourceParams" ((PCons PWild (PVar "rest"))) (EApp (EVar "sourceParams") (EVar "rest")))
(DTypeSig true "wParamDecl" (TyFun (TyCon "WParam") (TyCon "String")))
(DFunDef false "wParamDecl" ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $")) (EApp (EVar "wParamId") (EVar "p"))) (ELit (LString " (ref eq))"))))
(DTypeSig false "wParamLocal" (TyFun (TyCon "WParam") (TyCon "String")))
(DFunDef false "wParamLocal" ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "wParamId") (EVar "p"))) (ELit (LString " (ref eq))"))))
(DTypeSig true "synthParams" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "synthParams" ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (ELit (LString "__wparg")) (EApp (EVar "intToString") (EVar "i"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "n"))))
(DTypeSig true "zipPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyCon "WParam"))))))
(DFunDef false "zipPats" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "bs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "a")) (EApp (EApp (EVar "zipPats") (EVar "ps")) (EVar "bs"))))
(DFunDef false "zipPats" (PWild PWild) (EListLit))
(DTypeSig true "allPlainParams" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allPlainParams" ((PVar "pats")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))) (EVar "pats"))))
(DTypeSig true "closWrapperLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closWrapperLines" ((PVar "wrapper") (PVar "call") (PVar "arity")) (EApp (EApp (EApp (EVar "codeFuncLines") (EVar "wrapper")) (EVar "arity")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "closArgW") (EVar "arity"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "arity"))) (EListLit (EVar "call")))))
(DTypeSig true "codeFuncLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "codeFuncLines" ((PVar "name") (PVar "arity") (PVar "body")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "name")) (EVar "arity"))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))
(DTypeSig true "closArgW" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closArgW" ((PVar "arity") (PVar "i")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EApp (EVar "ParamPosition") (EVar "i"))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiArgs")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $argarr")) (ELit (LString "ref.as_non_null")))))
(DTypeSig true "selfClosureW" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "selfClosureW" (PWild (PCon "False")) (ETuple (EListLit) (EListLit)))
(DFunDef false "selfClosureW" ((PVar "arity") (PCon "True")) (EBlock (DoLet false false (PVar "cell") (EBinOp "++" (EBinOp "++" (ELit (LString "(ref $")) (EApp (EVar "$core.display") (EApp (EVar "WC.closTypeName") (EVar "arity")))) (ELit (LString ")")))) (DoExpr (ETuple (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WSelfClosure")) (ELit (LInt 0))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ")")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiSelf")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast ")) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WSelfClosure")) (ELit (LInt 0))))) (ELit (LString ""))))))))
(DTypeSig true "capLoadAt" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "capLoadAt" ((PVar "arity") (PTuple (PVar "i") (PVar "c"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WSelfClosure")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EVar "WC.closTypeName") (EVar "arity")))) (ELit (LString " $env"))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $argarr")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "c")))))
(DTypeSig true "syntheticEnv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "syntheticEnv" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "syntheticEnv" ((PCons (PVar "name") (PVar "rest")) (PVar "i") (PVar "env")) (EApp (EApp (EApp (EVar "syntheticEnv") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "WD.LocalSynthetic") (EVar "i"))) (EVar "env"))))
(DTypeSig false "argLoadPosition" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argLoadPosition" ((PVar "i")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiArgs")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $argarr")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "wParamId") (EApp (EVar "ParamPosition") (EVar "i"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "isPlainParam" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "joinWith" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false) (mem "syntheticLocalName" false))))
(DTypeSig false "codeTypeW" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeTypeW" ((PVar "arity")) (EApp (EVar "WC.codeTypeName") (EVar "arity")))
(DTypeSig true "codeOperandsW" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "codeOperandsW" ((PVar "arity")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EBinOp "+" (EVar "arity") (ELit (LInt 1))) (ELit (LInt 2))))
(DTypeSig true "codeShapeW" (TyFun (TyCon "Int") (TyCon "WasmShape")))
(DFunDef false "codeShapeW" ((PVar "arity")) (EApp (EApp (EVar "FuncOfType") (EApp (EVar "codeTypeW") (EVar "arity"))) (EApp (EVar "codeOperandsW") (EVar "arity"))))
(DTypeSig true "codeHeadW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "codeHeadW" ((PVar "name") (PVar "arity")) (EBlock (DoLet false false (PVar "params") (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "wParamDecl")) (EApp (EVar "synthWParams") (EVar "arity")))) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiArgs")) (ELit (LInt 0))))) (ELit (LString " (ref $argarr))"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (type $"))) (EApp (EVar "$core.display") (EApp (EVar "codeTypeW") (EVar "arity")))) (ELit (LString ") (param "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiSelf")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString " (result (ref eq))"))))))
(DTypeSig true "codeParamLocalsW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "codeParamLocalsW" ((PVar "arity")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EListLit) (EApp (EApp (EMethodRef "map") (EVar "wParamLocal")) (EApp (EVar "synthWParams") (EVar "arity")))))
(DTypeSig true "codeParamLoadsW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "codeParamLoadsW" ((PVar "arity")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EListLit) (EApp (EApp (EDictApp "flatMap") (EVar "argLoadPosition")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "arity")))))
(DData Public "WParam" () ((variant "WSource" (ConPos (TyCon "String"))) (variant "ParamPosition" (ConPos (TyCon "Int")))) ())
(DTypeSig true "synthWParams" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "WParam"))))
(DFunDef false "synthWParams" ((PVar "n")) (EApp (EApp (EMethodRef "map") (EVar "ParamPosition")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "n"))))
(DTypeSig true "wParamId" (TyFun (TyCon "WParam") (TyCon "String")))
(DFunDef false "wParamId" ((PCon "WSource" (PVar "name"))) (EApp (EVar "gname") (EVar "name")))
(DFunDef false "wParamId" ((PCon "ParamPosition" (PVar "i"))) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "WN.WPosition")) (EVar "i"))))
(DTypeSig true "sourceParams" (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sourceParams" ((PList)) (EListLit))
(DFunDef false "sourceParams" ((PCons (PCon "WSource" (PVar "n")) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "sourceParams") (EVar "rest"))))
(DFunDef false "sourceParams" ((PCons PWild (PVar "rest"))) (EApp (EVar "sourceParams") (EVar "rest")))
(DTypeSig true "wParamDecl" (TyFun (TyCon "WParam") (TyCon "String")))
(DFunDef false "wParamDecl" ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $")) (EApp (EVar "wParamId") (EVar "p"))) (ELit (LString " (ref eq))"))))
(DTypeSig false "wParamLocal" (TyFun (TyCon "WParam") (TyCon "String")))
(DFunDef false "wParamLocal" ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "wParamId") (EVar "p"))) (ELit (LString " (ref eq))"))))
(DTypeSig true "synthParams" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "synthParams" ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (ELit (LString "__wparg")) (EApp (EVar "intToString") (EVar "i"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "n"))))
(DTypeSig true "zipPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyCon "WParam"))))))
(DFunDef false "zipPats" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "bs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "a")) (EApp (EApp (EVar "zipPats") (EVar "ps")) (EVar "bs"))))
(DFunDef false "zipPats" (PWild PWild) (EListLit))
(DTypeSig true "allPlainParams" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allPlainParams" ((PVar "pats")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))) (EVar "pats"))))
(DTypeSig true "closWrapperLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closWrapperLines" ((PVar "wrapper") (PVar "call") (PVar "arity")) (EApp (EApp (EApp (EVar "codeFuncLines") (EVar "wrapper")) (EVar "arity")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "closArgW") (EVar "arity"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "arity"))) (EListLit (EVar "call")))))
(DTypeSig true "codeFuncLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "codeFuncLines" ((PVar "name") (PVar "arity") (PVar "body")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "name")) (EVar "arity"))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))
(DTypeSig true "closArgW" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closArgW" ((PVar "arity") (PVar "i")) (EIf (EApp (EVar "WC.isDirectArity") (EVar "arity")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EApp (EVar "ParamPosition") (EVar "i"))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiArgs")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $argarr")) (ELit (LString "ref.as_non_null")))))
(DTypeSig true "selfClosureW" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "selfClosureW" (PWild (PCon "False")) (ETuple (EListLit) (EListLit)))
(DFunDef false "selfClosureW" ((PVar "arity") (PCon "True")) (EBlock (DoLet false false (PVar "cell") (EBinOp "++" (EBinOp "++" (ELit (LString "(ref $")) (EApp (EVar "$core.display") (EApp (EVar "WC.closTypeName") (EVar "arity")))) (ELit (LString ")")))) (DoExpr (ETuple (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WSelfClosure")) (ELit (LInt 0))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ")")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiSelf")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast ")) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WSelfClosure")) (ELit (LInt 0))))) (ELit (LString ""))))))))
(DTypeSig true "capLoadAt" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "capLoadAt" ((PVar "arity") (PTuple (PVar "i") (PVar "c"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WSelfClosure")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EVar "WC.closTypeName") (EVar "arity")))) (ELit (LString " $env"))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $argarr")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "c")))))
(DTypeSig true "syntheticEnv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "syntheticEnv" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "syntheticEnv" ((PCons (PVar "name") (PVar "rest")) (PVar "i") (PVar "env")) (EApp (EApp (EApp (EVar "syntheticEnv") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "WD.LocalSynthetic") (EVar "i"))) (EVar "env"))))
(DTypeSig false "argLoadPosition" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argLoadPosition" ((PVar "i")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiArgs")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $argarr")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "wParamId") (EApp (EVar "ParamPosition") (EVar "i"))))))
