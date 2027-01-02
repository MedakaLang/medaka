# META
source_lines=98
stages=DESUGAR,MARK
# SOURCE
-- The profile a built program hands to the kernel before its `main` runs
-- (`mdk_program_profile`, runtime/medaka_rt.c): what `main` is checked to
-- perform, in the lines `medakaConfineRun` reads.  `medaka build` bakes it
-- into the binary, so the kernel holds the program, the programs it starts
-- and its foreign code to the row `main` was checked at
-- (docs/design/HOST-AUTHORITY-DESIGN.md, rule 2).  `medaka manifest` prints
-- that row for a policy to grant, and prints a path that climbs (`../x/*`) as
-- the whole label; the profile keeps the element.
import types.tc_drive.{DriveOutputs}
import frontend.ast.{TyConOrigin(..)}
import types.capability_manifest.{
  CapabilityManifest(..),
  FrozenAtom(..),
  FrozenAuthority(..),
  InvocationProtocol(..),
  ManifestLookup(..),
  ManifestRequest(..),
  ManifestRequirement(..),
  lookupManifest,
}
import types.effect_domain.{
  Param(..), canonParam, pathSpelling, programSpelling
}
import string.{byteLength, contains, join}

-- The variable `medaka build` sets for its emitter child when the binary is
-- to hold itself.  Every other emission bakes no profile.
export
confineEmitEnv : String
confineEmitEnv = "MEDAKA_EMIT_CONFINE"

-- The profile of the entry [requirement] names, when the drive published its
-- executed manifest.
export
programProfile : ManifestRequirement -> DriveOutputs -> Option String
programProfile RawUnchecked _ = None
programProfile (CheckedEntry entry protocol) outputs =
  let request = ManifestRequest { entry = entry, protocol = protocol }
  match (
    protocol,
    lookupManifest request outputs.doManifestRequests outputs.doManifests,
  )
    (ExecutedMain, Published manifest) => Some (manifestProfile manifest)
    _ => None

-- One line for each thing [manifest] performs that the kernel can hold: `R`,
-- `W`, `X` for `FileRead`, `FileWrite`, `Exec` performed at any element and
-- `r`, `w`, `x` before one element, spelled as `medaka manifest` prints it;
-- `N` for `Net`, `L` for `FileLink`, `F` for `FFI`.  An authority with no
-- element spelling counts as the whole label, and so does one with an
-- element the runtime would not read back as one line: the profile may be
-- wider than the checked row and never narrower.  A label of the program's
-- own is no host label, whatever it is called.
manifestProfile : CapabilityManifest -> String
manifestProfile manifest =
  let host = filter (atom => isBuiltin atom.origin) manifest.atoms
  let performs label = any (atom => atom.label == label) host
  let fileLines whole one label =
    flatMap (labelLines whole one) (filter (atom => atom.label == label) host)
  let flag line label = if performs label then [line] else []
  join
    "\n"
    (fileLines "R" "r" "FileRead"
      ++ fileLines "W" "w" "FileWrite"
      ++ fileLines "X" "x" "Exec"
      ++ flag "N" "Net"
      ++ flag "L" "FileLink"
      ++ flag "F" "FFI")

isBuiltin : TyConOrigin -> Bool
isBuiltin OriginBuiltin = True
isBuiltin _ = False

labelLines : String -> String -> FrozenAtom -> List String
labelLines whole one atom = match authorityElements atom.authority
  Some elements if all readsAsOneLine elements => map (one ++ _) elements
  _ => [whole]

-- Whether the runtime reads [element] back as one line: a line break ends the
-- line, a NUL ends the profile for C, and the runtime takes no line longer
-- than a path.
readsAsOneLine : String -> Bool
readsAsOneLine element =
  not (contains "\n" element || contains "\u{0}" element)
    && byteLength element < 4000

-- The elements an authority admits, or `None` when it admits the whole label
-- or has no element spelling.
authorityElements : FrozenAuthority -> Option (List String)
authorityElements (FrozenConst p) = match canonParam p
  PPath (Some s) => Some [pathSpelling s]
  PPrefix (Some s) => Some [s]
  PProgram (Some s) => Some [programSpelling s]
  _ => None
authorityElements (FrozenJoin parts) =
  map (flatMap identity) (traverse authorityElements parts)
authorityElements (FrozenVar _) = None
authorityElements (FrozenProduct _) = None
# DESUGAR
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "InvocationProtocol" true) (mem "ManifestLookup" true) (mem "ManifestRequest" true) (mem "ManifestRequirement" true) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "pathSpelling" false) (mem "programSpelling" false))))
(DUse false (UseGroup ("string") ((mem "byteLength" false) (mem "contains" false) (mem "join" false))))
(DTypeSig true "confineEmitEnv" (TyCon "String"))
(DFunDef false "confineEmitEnv" () (ELit (LString "MEDAKA_EMIT_CONFINE")))
(DTypeSig true "programProfile" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "programProfile" ((PCon "RawUnchecked") PWild) (EVar "None"))
(DFunDef false "programProfile" ((PCon "CheckedEntry" (PVar "entry") (PVar "protocol")) (PVar "outputs")) (EBlock (DoLet false false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EVar "entry")) (fa "protocol" (EVar "protocol"))))) (DoExpr (EMatch (ETuple (EVar "protocol") (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EVar "outputs") "doManifestRequests")) (EFieldAccess (EVar "outputs") "doManifests"))) (arm (PTuple (PCon "ExecutedMain") (PCon "Published" (PVar "manifest"))) () (EApp (EVar "Some") (EApp (EVar "manifestProfile") (EVar "manifest")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "manifestProfile" (TyFun (TyCon "CapabilityManifest") (TyCon "String")))
(DFunDef false "manifestProfile" ((PVar "manifest")) (EBlock (DoLet false false (PVar "host") (EApp (EApp (EVar "filter") (ELam ((PVar "atom")) (EApp (EVar "isBuiltin") (EFieldAccess (EVar "atom") "origin")))) (EFieldAccess (EVar "manifest") "atoms"))) (DoLet false true (PVar "performs") (ELam ((PVar "label")) (EApp (EApp (EVar "any") (ELam ((PVar "atom")) (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "label")))) (EVar "host")))) (DoLet false true (PVar "fileLines") (ELam ((PVar "whole")) (ELam ((PVar "one")) (ELam ((PVar "label")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "labelLines") (EVar "whole")) (EVar "one"))) (EApp (EApp (EVar "filter") (ELam ((PVar "atom")) (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "label")))) (EVar "host"))))))) (DoLet false true (PVar "flag") (ELam ((PVar "line")) (ELam ((PVar "label")) (EIf (EApp (EVar "performs") (EVar "label")) (EListLit (EVar "line")) (EListLit))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "R"))) (ELit (LString "r"))) (ELit (LString "FileRead"))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "W"))) (ELit (LString "w"))) (ELit (LString "FileWrite")))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "X"))) (ELit (LString "x"))) (ELit (LString "Exec")))) (EApp (EApp (EVar "flag") (ELit (LString "N"))) (ELit (LString "Net")))) (EApp (EApp (EVar "flag") (ELit (LString "L"))) (ELit (LString "FileLink")))) (EApp (EApp (EVar "flag") (ELit (LString "F"))) (ELit (LString "FFI"))))))))
(DTypeSig false "isBuiltin" (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))
(DFunDef false "isBuiltin" ((PCon "OriginBuiltin")) (EVar "True"))
(DFunDef false "isBuiltin" (PWild) (EVar "False"))
(DTypeSig false "labelLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "labelLines" ((PVar "whole") (PVar "one") (PVar "atom")) (EMatch (EApp (EVar "authorityElements") (EFieldAccess (EVar "atom") "authority")) (arm (PCon "Some" (PVar "elements")) ((GBool (EApp (EApp (EVar "all") (EVar "readsAsOneLine")) (EVar "elements")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "one") (EVar "$sec$s")))) (EVar "elements"))) (arm PWild () (EListLit (EVar "whole")))))
(DTypeSig false "readsAsOneLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "readsAsOneLine" ((PVar "element")) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "element")) (EApp (EApp (EVar "contains") (ELit (LString "\0"))) (EVar "element")))) (EBinOp "<" (EApp (EVar "byteLength") (EVar "element")) (ELit (LInt 4000)))))
(DTypeSig false "authorityElements" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "authorityElements" ((PCon "FrozenConst" (PVar "p"))) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EApp (EVar "pathSpelling") (EVar "s"))))) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EVar "s")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EApp (EVar "programSpelling") (EVar "s"))))) (arm PWild () (EVar "None"))))
(DFunDef false "authorityElements" ((PCon "FrozenJoin" (PVar "parts"))) (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (EVar "identity"))) (EApp (EApp (EVar "traverse") (EVar "authorityElements")) (EVar "parts"))))
(DFunDef false "authorityElements" ((PCon "FrozenVar" PWild)) (EVar "None"))
(DFunDef false "authorityElements" ((PCon "FrozenProduct" PWild)) (EVar "None"))
# MARK
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "InvocationProtocol" true) (mem "ManifestLookup" true) (mem "ManifestRequest" true) (mem "ManifestRequirement" true) (mem "lookupManifest" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "pathSpelling" false) (mem "programSpelling" false))))
(DUse false (UseGroup ("string") ((mem "byteLength" false) (mem "contains" false) (mem "join" false))))
(DTypeSig true "confineEmitEnv" (TyCon "String"))
(DFunDef false "confineEmitEnv" () (ELit (LString "MEDAKA_EMIT_CONFINE")))
(DTypeSig true "programProfile" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "DriveOutputs") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "programProfile" ((PCon "RawUnchecked") PWild) (EVar "None"))
(DFunDef false "programProfile" ((PCon "CheckedEntry" (PVar "entry") (PVar "protocol")) (PVar "outputs")) (EBlock (DoLet false false (PVar "request") (ERecordCreate "ManifestRequest" ((fa "entry" (EVar "entry")) (fa "protocol" (EVar "protocol"))))) (DoExpr (EMatch (ETuple (EVar "protocol") (EApp (EApp (EApp (EVar "lookupManifest") (EVar "request")) (EFieldAccess (EVar "outputs") "doManifestRequests")) (EFieldAccess (EVar "outputs") "doManifests"))) (arm (PTuple (PCon "ExecutedMain") (PCon "Published" (PVar "manifest"))) () (EApp (EVar "Some") (EApp (EVar "manifestProfile") (EVar "manifest")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "manifestProfile" (TyFun (TyCon "CapabilityManifest") (TyCon "String")))
(DFunDef false "manifestProfile" ((PVar "manifest")) (EBlock (DoLet false false (PVar "host") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "atom")) (EApp (EVar "isBuiltin") (EFieldAccess (EVar "atom") "origin")))) (EFieldAccess (EVar "manifest") "atoms"))) (DoLet false true (PVar "performs") (ELam ((PVar "label")) (EApp (EApp (EDictApp "any") (ELam ((PVar "atom")) (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "label")))) (EVar "host")))) (DoLet false true (PVar "fileLines") (ELam ((PVar "whole")) (ELam ((PVar "one")) (ELam ((PVar "label")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "labelLines") (EVar "whole")) (EVar "one"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "atom")) (EBinOp "==" (EFieldAccess (EVar "atom") "label") (EVar "label")))) (EVar "host"))))))) (DoLet false true (PVar "flag") (ELam ((PVar "line")) (ELam ((PVar "label")) (EIf (EApp (EVar "performs") (EVar "label")) (EListLit (EVar "line")) (EListLit))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "R"))) (ELit (LString "r"))) (ELit (LString "FileRead"))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "W"))) (ELit (LString "w"))) (ELit (LString "FileWrite")))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "X"))) (ELit (LString "x"))) (ELit (LString "Exec")))) (EApp (EApp (EVar "flag") (ELit (LString "N"))) (ELit (LString "Net")))) (EApp (EApp (EVar "flag") (ELit (LString "L"))) (ELit (LString "FileLink")))) (EApp (EApp (EVar "flag") (ELit (LString "F"))) (ELit (LString "FFI"))))))))
(DTypeSig false "isBuiltin" (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))
(DFunDef false "isBuiltin" ((PCon "OriginBuiltin")) (EVar "True"))
(DFunDef false "isBuiltin" (PWild) (EVar "False"))
(DTypeSig false "labelLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "labelLines" ((PVar "whole") (PVar "one") (PVar "atom")) (EMatch (EApp (EVar "authorityElements") (EFieldAccess (EVar "atom") "authority")) (arm (PCon "Some" (PVar "elements")) ((GBool (EApp (EApp (EDictApp "all") (EVar "readsAsOneLine")) (EVar "elements")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "one") (EVar "$sec$s")))) (EVar "elements"))) (arm PWild () (EListLit (EVar "whole")))))
(DTypeSig false "readsAsOneLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "readsAsOneLine" ((PVar "element")) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "element")) (EApp (EApp (EVar "contains") (ELit (LString "\0"))) (EVar "element")))) (EBinOp "<" (EApp (EVar "byteLength") (EVar "element")) (ELit (LInt 4000)))))
(DTypeSig false "authorityElements" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "authorityElements" ((PCon "FrozenConst" (PVar "p"))) (EMatch (EApp (EVar "canonParam") (EVar "p")) (arm (PCon "PPath" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EApp (EVar "pathSpelling") (EVar "s"))))) (arm (PCon "PPrefix" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EVar "s")))) (arm (PCon "PProgram" (PCon "Some" (PVar "s"))) () (EApp (EVar "Some") (EListLit (EApp (EVar "programSpelling") (EVar "s"))))) (arm PWild () (EVar "None"))))
(DFunDef false "authorityElements" ((PCon "FrozenJoin" (PVar "parts"))) (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (EVar "identity"))) (EApp (EApp (EMethodRef "traverse") (EVar "authorityElements")) (EVar "parts"))))
(DFunDef false "authorityElements" ((PCon "FrozenVar" PWild)) (EVar "None"))
(DFunDef false "authorityElements" ((PCon "FrozenProduct" PWild)) (EVar "None"))
