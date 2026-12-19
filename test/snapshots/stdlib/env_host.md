# META
source_lines=21
stages=DESUGAR,MARK
# SOURCE
{- | The environment primitives under a second name, for `env` to call.

   `env` defines `args`, `currentDir` and `executablePath` itself, so inside
   `env` those names are its own and the primitives cannot be written. Each
   function here is the primitive. A program calls `env`, or the primitive by
   its own name. -}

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
