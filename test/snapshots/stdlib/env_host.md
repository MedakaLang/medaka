# META
source_lines=20
stages=DESUGAR,MARK
# SOURCE
{- | The environment primitives under a second name, for `env` to call.

   A program has no use for this module. Call `env`, or the primitives
   themselves, which are in scope without an import: `argsRaw` here is the
   primitive `args`. -}

{- | The primitive `args`. -}
export
argsRaw : Unit -> List String
argsRaw () = args ()

{- | The primitive `currentDir`. -}
export
currentDirRaw : Unit -> <Env> Result String String
currentDirRaw () = currentDir ()

{- | The primitive `executablePath`. -}
export
executablePathRaw : Unit -> <Env> String
executablePathRaw () = executablePath ()
# DESUGAR
(DTypeSig true "argsRaw" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argsRaw" ((PLit LUnit)) (EApp (EVar "args") (ELit LUnit)))
(DTypeSig true "currentDirRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "currentDirRaw" ((PLit LUnit)) (EApp (EVar "currentDir") (ELit LUnit)))
(DTypeSig true "executablePathRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "executablePathRaw" ((PLit LUnit)) (EApp (EVar "executablePath") (ELit LUnit)))
# MARK
(DTypeSig true "argsRaw" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argsRaw" ((PLit LUnit)) (EApp (EVar "args") (ELit LUnit)))
(DTypeSig true "currentDirRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "currentDirRaw" ((PLit LUnit)) (EApp (EVar "currentDir") (ELit LUnit)))
(DTypeSig true "executablePathRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DFunDef false "executablePathRaw" ((PLit LUnit)) (EApp (EVar "executablePath") (ELit LUnit)))
