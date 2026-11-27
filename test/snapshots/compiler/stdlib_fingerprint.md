# META
source_lines=63
stages=DESUGAR,MARK
# SOURCE
-- The identity of a stdlib's sources: the module ids a package covers and the
-- fingerprint a package carries. A leaf, so the verb that links a program
-- against a package can check it without importing the package's emitter.

import support.path.{hostText}
import backend.package_identity_sexp.{hash}
import bytes as B
import fs.{walkFiles}
import list.{sort, zipWith}
import string.{join, endsWith, stripPrefix, stripSuffix, replaceAll}

-- Every non-test module under the stdlib root [root] but `runtime`, as module
-- ids in sorted order.
export
packageModules : String -> <FileRead> Result String (List String)
packageModules root = do
  paths <- mapErr hostText (walkFiles root)
  Ok
    (sort
      (flatMap
        (path => match moduleIdOf root path
          Some mid => [mid]
          None => [])
        paths))

moduleIdOf : String -> String -> Option String
moduleIdOf root path = do
  below <- stripPrefix "\{root}/" path
  stem <- stripSuffix ".mdk" below
  if endsWith "_test" stem || stem == "runtime" then
    None
  else
    Some (replaceAll "/" "." stem)

-- One module's share of the fingerprint: its id, its byte length and its text,
-- so no byte can move across a module boundary without changing the hash.
moduleRow : String -> String -> String
moduleRow mid text =
  "\{mid}\n\{intToString (B.length (B.encodeUtf8 text))}\n\{text}\n"

-- The fingerprint of the stdlib under [root]: the hash of `runtime.mdk` and
-- `core.mdk` (their texts [rsrc] and [csrc]) and of every other package
-- module's source in module-id order. A package carries it in its identity, and
-- a program is lowered against a package only when the sources it is lowered
-- from hash to the same value, so both sides derive it here.
export
stdlibFingerprint : String ->
  String ->
  String ->
  <FileRead> Result String String
stdlibFingerprint root rsrc csrc = do
  ids <- packageModules root
  let others = filter (/= "core") ids
  sources <- traverse
    (mid => mapErr hostText (readFile "\{root}/\{replaceAll "." "/" mid}.mdk"))
    others
  Ok
    (hash
      (join
        ""
        (moduleRow "runtime" rsrc
          :: moduleRow "core" csrc
          :: zipWith moduleRow others sources)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "hash" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("fs") ((mem "walkFiles" false))))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "endsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "replaceAll" false))))
(DTypeSig true "packageModules" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "packageModules" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "walkFiles") (EVar "root")))) (ELam ((PVar "paths")) (EApp (EVar "Ok") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdOf") (EVar "root")) (EVar "path")) (arm (PCon "Some" (PVar "mid")) () (EListLit (EVar "mid"))) (arm (PCon "None") () (EListLit))))) (EVar "paths")))))))
(DTypeSig false "moduleIdOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "moduleIdOf" ((PVar "root") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "path"))) (ELam ((PVar "below")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "below"))) (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EVar "stem") (ELit (LString "runtime")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "/"))) (ELit (LString "."))) (EVar "stem")))))))))
(DTypeSig false "moduleRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleRow" ((PVar "mid") (PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "B.length") (EApp (EVar "B.encodeUtf8") (EVar "text")))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n"))))
(DTypeSig true "stdlibFingerprint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "stdlibFingerprint" ((PVar "root") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "packageModules") (EVar "root"))) (ELam ((PVar "ids")) (ELet false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "core"))))) (EVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "mid")) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk"))))))) (EVar "others"))) (ELam ((PVar "sources")) (EApp (EVar "Ok") (EApp (EVar "hash") (EApp (EApp (EVar "join") (ELit (LString ""))) (EBinOp "::" (EApp (EApp (EVar "moduleRow") (ELit (LString "runtime"))) (EVar "rsrc")) (EBinOp "::" (EApp (EApp (EVar "moduleRow") (ELit (LString "core"))) (EVar "csrc")) (EApp (EApp (EApp (EVar "zipWith") (EVar "moduleRow")) (EVar "others")) (EVar "sources")))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "hash" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("fs") ((mem "walkFiles" false))))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "endsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "replaceAll" false))))
(DTypeSig true "packageModules" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "packageModules" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "walkFiles") (EVar "root")))) (ELam ((PVar "paths")) (EApp (EVar "Ok") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdOf") (EVar "root")) (EVar "path")) (arm (PCon "Some" (PVar "mid")) () (EListLit (EVar "mid"))) (arm (PCon "None") () (EListLit))))) (EVar "paths")))))))
(DTypeSig false "moduleIdOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "moduleIdOf" ((PVar "root") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "path"))) (ELam ((PVar "below")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "below"))) (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EVar "stem") (ELit (LString "runtime")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "/"))) (ELit (LString "."))) (EVar "stem")))))))))
(DTypeSig false "moduleRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleRow" ((PVar "mid") (PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "B.length") (EApp (EVar "B.encodeUtf8") (EVar "text")))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n"))))
(DTypeSig true "stdlibFingerprint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "stdlibFingerprint" ((PVar "root") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "packageModules") (EVar "root"))) (ELam ((PVar "ids")) (ELet false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "core"))))) (EVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "mid")) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk"))))))) (EVar "others"))) (ELam ((PVar "sources")) (EApp (EVar "Ok") (EApp (EMethodRef "hash") (EApp (EApp (EVar "join") (ELit (LString ""))) (EBinOp "::" (EApp (EApp (EVar "moduleRow") (ELit (LString "runtime"))) (EVar "rsrc")) (EBinOp "::" (EApp (EApp (EVar "moduleRow") (ELit (LString "core"))) (EVar "csrc")) (EApp (EApp (EApp (EVar "zipWith") (EVar "moduleRow")) (EVar "others")) (EVar "sources")))))))))))))
