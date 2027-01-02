# META
source_lines=221
stages=DESUGAR,MARK
# SOURCE
-- The externs over an open file, which check the path the file was opened at as well
-- as the name each call gives.

import eval.canonical_path.{resolveElement, formAdmits, canonPath}
import eval.confine.{
  fileBounds, holdsNul, nulMessage, Confined(..), confineFileBounds,
  confineCanonical, refusal
}
import eval.file_place.{Leaf(..)}
import eval.marshal.{unString, vIntArray, unIntArray}
import eval.performed_log.{asEvaluator}
import eval.value.{Value(..)}
import hash_map as HM
import support.util.{anyList, allList, isEmptyL}

-- `mdk_file_error_kind(EINVAL)`.
einvalKind : Int
einvalKind = 4

-- `MDK_NOT_CAPABLE` (runtime/medaka_rt.c).
notCapableKind : Int
notCapableKind = 9

-- The stream answer to a NUL path.
nulStreamErr : Value e
nulStreamErr = VCon "Err" [VTuple [VInt einvalKind, VString nulMessage]]

streamResult : (a -> Value e) -> Result (Int, String) a -> Value e
streamResult f (Ok value) = VCon "Ok" [f value]
streamResult _ (Err (kind, message)) =
  VCon "Err" [VTuple [VInt kind, VString message]]

streamConfined : Bool ->
  Value <IO> ->
  Value <IO> ->
  (Unit -> <IO> Value <IO>) ->
  <IO> Value <IO>
streamConfined write (VList elems) path k =
  if holdsNul path then
    nulStreamErr
  else
    streamAnswer
      (confineFileBounds write Followed (map unString elems) (unString path))
      k
streamConfined _ _ _ _ =
  panic "file stream: the granted authority is not a List"

streamAnswer : Confined -> (Unit -> <IO> Value <IO>) -> <IO> Value <IO>
streamAnswer Goes k = k ()
streamAnswer (RefusedWith message) _ =
  VCon "Err" [VTuple [VInt notCapableKind, VString message]]
streamAnswer (FailsWith token said) _ =
  let kind = fileErrorKind token
  -- As `mdk_file_error`: an error of no kind of its own keeps its token.
  let message = if kind == 7 then "\{token}: \{said}" else said
  VCon "Err" [VTuple [VInt kind, VString message]]

-- `mdk_file_error_kind`, by the token of the host's error.
fileErrorKind : String -> Int
fileErrorKind "ENOENT" = 1
fileErrorKind "EACCES" = 2
fileErrorKind "EPERM" = 2
fileErrorKind "EEXIST" = 3
fileErrorKind "EINVAL" = einvalKind
fileErrorKind "EOVERFLOW" = einvalKind
fileErrorKind "EISDIR" = 5
fileErrorKind "EBADF" = 6
fileErrorKind "ENOTDIR" = 8
fileErrorKind _ = 7

-- The path each open stream was opened by and the canonical path that had then,
-- by the stream's token; `None` for a path with no canonical form.
streamPaths : HM.HashMap Int (String, Option String)
streamPaths = HM.new ()

export
grantedOpen : Bool -> (Value <IO> -> <IO> Value <IO>) -> Value <IO>
grantedOpen write f =
  VPrim (a => VPrim (g => streamConfined write g a (_ => openedStream a (f a))))

openedStream : Value <IO> -> Value <IO> -> <IO> Value <IO>
openedStream path (opened@(VCon "Ok" [VInt token])) =
  let text = unString path
  let canonical = asEvaluator (_ => canonPath False text)
  HM.insertInPlace token (text, canonical) streamPaths
  opened
openedStream _ refused = refused

-- An operation on an open stream.  The name given may since stand for another
-- file, so the grant and the bounds must admit both what it names now and the
-- path the stream was opened at, as `mdk_file_stream_check`
-- (runtime/medaka_rt.c) requires.  Both are judged by the canonical form: the
-- file is already open, and no call is made by the name.  A handle no longer
-- open is asked of the host before any path is judged, as the runtime asks: it
-- holds no such stream, so it reaches no file and answers what the handle is.
export
grantedStream : Bool ->
  (Value <IO> -> Value <IO> -> Value <IO> -> <IO> Value <IO>) ->
  Value <IO>
grantedStream write f = VPrim (a => VPrim (b => VPrim (c => VPrim (g =>
  if not (streamIsOpen b) then
    f a b c
  else
    streamNamed
      write
      g
      a
      (_ => streamAnswer (refusal (openedOutside write g b)) (_ => f a b c))))))

streamNamed : Bool ->
  Value <IO> ->
  Value <IO> ->
  (Unit -> <IO> Value <IO>) ->
  <IO> Value <IO>
streamNamed write (VList elems) path k =
  if holdsNul path then
    nulStreamErr
  else
    let named = asEvaluator (_ =>
      let text = unString path
      confineCanonical text write Followed (map unString elems) text)
    streamAnswer (refusal named) k
streamNamed _ _ _ _ = panic "file stream: the granted authority is not a List"

streamIsOpen : Value <IO> -> Bool
streamIsOpen (VInt token) = HM.has token streamPaths
streamIsOpen _ = True

-- The refusal names the path the stream was opened by: where that led is
-- outside the bound now in force, and is not told.
openedOutside : Bool ->
  Value <IO> ->
  Value <IO> ->
  <FileRead, FileWrite | e> Option String
openedOutside write (VList elems) (VInt token) = match HM.get token streamPaths
  Some (path, Some canon) if not
    (canonAdmitted write (map unString elems) canon) =>
    Some "\{path} is outside the granted authority"
  _ => None
openedOutside _ _ _ = None

-- Whether [grant], its elements resolved now, and every bound in force admit
-- the canonical path [canon].
canonAdmitted : Bool -> List String -> String -> <FileRead, FileWrite | e> Bool
canonAdmitted write grant canon =
  let forms = asEvaluator (_ => map (resolveElement False) grant)
  let admitted held = isEmptyL held || anyList (formAdmits False canon) held
  admitted forms
    && allList
      ((mode, _, held, _) => mode /= write || admitted held)
      fileBounds.value

export
grantedStreamClose : (Value <IO> -> Value <IO> -> <IO> Value <IO>) -> Value <IO>
grantedStreamClose f =
  VPrim (a => VPrim (b => VPrim (_ => closedStream b (f a b))))

closedStream : Value <IO> -> Value <IO> -> Value <IO>
closedStream (VInt token) (closed@(VCon "Ok" _)) =
  HM.deleteInPlace token streamPaths
  closed
closedStream _ answer = answer

export
pFileOpenRead : Value e -> <FileRead | e> Value e
pFileOpenRead (VString path) = streamResult VInt (fileOpenReadRaw path)
pFileOpenRead _ = panic "fileOpenReadRaw: expected String"

export
pFileOpenWrite : Value e -> <FileWrite | e> Value e
pFileOpenWrite (VString path) = streamResult VInt (fileOpenWriteRaw path)
pFileOpenWrite _ = panic "fileOpenWriteRaw: expected String"

export
pFileOpenAppend : Value e -> <FileWrite | e> Value e
pFileOpenAppend (VString path) = streamResult VInt (fileOpenAppendRaw path)
pFileOpenAppend _ = panic "fileOpenAppendRaw: expected String"

export
pFileRead : Value e -> Value e -> Value e -> <FileRead | e> Value e
pFileRead (VString path) (VInt token) (VInt count) =
  streamResult vIntArray (fileReadRaw path token count)
pFileRead _ _ _ = panic "fileReadRaw: expected String Int Int"

export
pFileWrite : Value e -> Value e -> Value e -> <FileWrite | e> Value e
pFileWrite (VString path) (VInt token) value =
  streamResult (_ => VUnit) (fileWriteRaw path token (unIntArray value))
pFileWrite _ _ _ = panic "fileWriteRaw: expected String Int (Array Int)"

export
pFileWriteBlock : Value e -> Value e -> Value e -> <FileWrite | e> Value e
pFileWriteBlock (VString path) (VInt token) (VByteBlock b) =
  streamResult
    (_ => VUnit)
    (fileWriteBlockRaw path token (byteBlockFromIntArray b))
pFileWriteBlock _ _ _ = panic "fileWriteBlockRaw: expected String Int ByteBlock"

export
pFileSeekRead : Value e -> Value e -> Value e -> <FileRead | e> Value e
pFileSeekRead (VString path) (VInt token) (VInt offset) =
  streamResult (_ => VUnit) (fileSeekReadRaw path token offset)
pFileSeekRead _ _ _ = panic "fileSeekReadRaw: expected String Int Int"

export
pFileSeekWrite : Value e -> Value e -> Value e -> <FileWrite | e> Value e
pFileSeekWrite (VString path) (VInt token) (VInt offset) =
  streamResult (_ => VUnit) (fileSeekWriteRaw path token offset)
pFileSeekWrite _ _ _ = panic "fileSeekWriteRaw: expected String Int Int"

export
pFileCloseRead : Value e -> Value e -> <FileRead | e> Value e
pFileCloseRead (VString path) (VInt token) =
  streamResult (_ => VUnit) (fileCloseReadRaw path token)
pFileCloseRead _ _ = panic "fileCloseReadRaw: expected String Int"

export
pFileCloseWrite : Value e -> Value e -> <FileWrite | e> Value e
pFileCloseWrite (VString path) (VInt token) =
  streamResult (_ => VUnit) (fileCloseWriteRaw path token)
pFileCloseWrite _ _ = panic "fileCloseWriteRaw: expected String Int"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "canonical_path") ((mem "resolveElement" false) (mem "formAdmits" false) (mem "canonPath" false))))
(DUse false (UseGroup ("eval" "confine") ((mem "fileBounds" false) (mem "holdsNul" false) (mem "nulMessage" false) (mem "Confined" true) (mem "confineFileBounds" false) (mem "confineCanonical" false) (mem "refusal" false))))
(DUse false (UseGroup ("eval" "file_place") ((mem "Leaf" true))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unString" false) (mem "vIntArray" false) (mem "unIntArray" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "asEvaluator" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "allList" false) (mem "isEmptyL" false))))
(DTypeSig false "einvalKind" (TyCon "Int"))
(DFunDef false "einvalKind" () (ELit (LInt 4)))
(DTypeSig false "notCapableKind" (TyCon "Int"))
(DFunDef false "notCapableKind" () (ELit (LInt 9)))
(DTypeSig false "nulStreamErr" (TyApp (TyCon "Value") (TyVar "e")))
(DFunDef false "nulStreamErr" () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "einvalKind")) (EApp (EVar "VString") (EVar "nulMessage")))))))
(DTypeSig false "streamResult" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyVar "a")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "streamResult" ((PVar "f") (PCon "Ok" (PVar "value"))) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "f") (EVar "value")))))
(DFunDef false "streamResult" (PWild (PCon "Err" (PTuple (PVar "kind") (PVar "message")))) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "kind")) (EApp (EVar "VString") (EVar "message")))))))
(DTypeSig false "streamConfined" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))))
(DFunDef false "streamConfined" ((PVar "write") (PCon "VList" (PVar "elems")) (PVar "path") (PVar "k")) (EIf (EApp (EVar "holdsNul") (EVar "path")) (EVar "nulStreamErr") (EApp (EApp (EVar "streamAnswer") (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "Followed")) (EApp (EApp (EVar "map") (EVar "unString")) (EVar "elems"))) (EApp (EVar "unString") (EVar "path")))) (EVar "k"))))
(DFunDef false "streamConfined" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "file stream: the granted authority is not a List"))))
(DTypeSig false "streamAnswer" (TyFun (TyCon "Confined") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "streamAnswer" ((PCon "Goes") (PVar "k")) (EApp (EVar "k") (ELit LUnit)))
(DFunDef false "streamAnswer" ((PCon "RefusedWith" (PVar "message")) PWild) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "notCapableKind")) (EApp (EVar "VString") (EVar "message")))))))
(DFunDef false "streamAnswer" ((PCon "FailsWith" (PVar "token") (PVar "said")) PWild) (EBlock (DoLet false false (PVar "kind") (EApp (EVar "fileErrorKind") (EVar "token"))) (DoLet false false (PVar "message") (EIf (EBinOp "==" (EVar "kind") (ELit (LInt 7))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))) (EVar "said"))) (DoExpr (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "kind")) (EApp (EVar "VString") (EVar "message")))))))))
(DTypeSig false "fileErrorKind" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "fileErrorKind" ((PLit (LString "ENOENT"))) (ELit (LInt 1)))
(DFunDef false "fileErrorKind" ((PLit (LString "EACCES"))) (ELit (LInt 2)))
(DFunDef false "fileErrorKind" ((PLit (LString "EPERM"))) (ELit (LInt 2)))
(DFunDef false "fileErrorKind" ((PLit (LString "EEXIST"))) (ELit (LInt 3)))
(DFunDef false "fileErrorKind" ((PLit (LString "EINVAL"))) (EVar "einvalKind"))
(DFunDef false "fileErrorKind" ((PLit (LString "EOVERFLOW"))) (EVar "einvalKind"))
(DFunDef false "fileErrorKind" ((PLit (LString "EISDIR"))) (ELit (LInt 5)))
(DFunDef false "fileErrorKind" ((PLit (LString "EBADF"))) (ELit (LInt 6)))
(DFunDef false "fileErrorKind" ((PLit (LString "ENOTDIR"))) (ELit (LInt 8)))
(DFunDef false "fileErrorKind" (PWild) (ELit (LInt 7)))
(DTypeSig false "streamPaths" (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "streamPaths" () (EApp (EVar "HM.new") (ELit LUnit)))
(DTypeSig true "grantedOpen" (TyFun (TyCon "Bool") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "grantedOpen" ((PVar "write") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EVar "streamConfined") (EVar "write")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EVar "openedStream") (EVar "a")) (EApp (EVar "f") (EVar "a"))))))))))
(DTypeSig false "openedStream" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "openedStream" ((PVar "path") (PAs "opened" (PCon "VCon" (PLit (LString "Ok")) (PList (PCon "VInt" (PVar "token")))))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "unString") (EVar "path"))) (DoLet false false (PVar "canonical") (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "text"))))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "token")) (ETuple (EVar "text") (EVar "canonical"))) (EVar "streamPaths"))) (DoExpr (EVar "opened"))))
(DFunDef false "openedStream" (PWild (PVar "refused")) (EVar "refused"))
(DTypeSig true "grantedStream" (TyFun (TyCon "Bool") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "grantedStream" ((PVar "write") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EIf (EApp (EVar "not") (EApp (EVar "streamIsOpen") (EVar "b"))) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")) (EApp (EApp (EApp (EApp (EVar "streamNamed") (EVar "write")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EVar "streamAnswer") (EApp (EVar "refusal") (EApp (EApp (EApp (EVar "openedOutside") (EVar "write")) (EVar "g")) (EVar "b")))) (ELam (PWild) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c"))))))))))))))))
(DTypeSig false "streamNamed" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))))
(DFunDef false "streamNamed" ((PVar "write") (PCon "VList" (PVar "elems")) (PVar "path") (PVar "k")) (EIf (EApp (EVar "holdsNul") (EVar "path")) (EVar "nulStreamErr") (EBlock (DoLet false false (PVar "named") (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "unString") (EVar "path"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "text")) (EVar "write")) (EVar "Followed")) (EApp (EApp (EVar "map") (EVar "unString")) (EVar "elems"))) (EVar "text"))))))) (DoExpr (EApp (EApp (EVar "streamAnswer") (EApp (EVar "refusal") (EVar "named"))) (EVar "k"))))))
(DFunDef false "streamNamed" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "file stream: the granted authority is not a List"))))
(DTypeSig false "streamIsOpen" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyCon "Bool")))
(DFunDef false "streamIsOpen" ((PCon "VInt" (PVar "token"))) (EApp (EApp (EVar "HM.has") (EVar "token")) (EVar "streamPaths")))
(DFunDef false "streamIsOpen" (PWild) (EVar "True"))
(DTypeSig false "openedOutside" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "openedOutside" ((PVar "write") (PCon "VList" (PVar "elems")) (PCon "VInt" (PVar "token"))) (EMatch (EApp (EApp (EVar "HM.get") (EVar "token")) (EVar "streamPaths")) (arm (PCon "Some" (PTuple (PVar "path") (PCon "Some" (PVar "canon")))) ((GBool (EApp (EVar "not") (EApp (EApp (EApp (EVar "canonAdmitted") (EVar "write")) (EApp (EApp (EVar "map") (EVar "unString")) (EVar "elems"))) (EVar "canon"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is outside the granted authority"))))) (arm PWild () (EVar "None"))))
(DFunDef false "openedOutside" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "canonAdmitted" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Bool"))))))
(DFunDef false "canonAdmitted" ((PVar "write") (PVar "grant") (PVar "canon")) (EBlock (DoLet false false (PVar "forms") (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EApp (EVar "map") (EApp (EVar "resolveElement") (EVar "False"))) (EVar "grant"))))) (DoLet false true (PVar "admitted") (ELam ((PVar "held")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "held")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "formAdmits") (EVar "False")) (EVar "canon"))) (EVar "held"))))) (DoExpr (EBinOp "&&" (EApp (EVar "admitted") (EVar "forms")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "mode") PWild (PVar "held") PWild)) (EBinOp "||" (EBinOp "/=" (EVar "mode") (EVar "write")) (EApp (EVar "admitted") (EVar "held"))))) (EFieldAccess (EVar "fileBounds") "value"))))))
(DTypeSig true "grantedStreamClose" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedStreamClose" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam (PWild) (EApp (EApp (EVar "closedStream") (EVar "b")) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b"))))))))))
(DTypeSig false "closedStream" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "closedStream" ((PCon "VInt" (PVar "token")) (PAs "closed" (PCon "VCon" (PLit (LString "Ok")) PWild))) (EBlock (DoExpr (EApp (EApp (EVar "HM.deleteInPlace") (EVar "token")) (EVar "streamPaths"))) (DoExpr (EVar "closed"))))
(DFunDef false "closedStream" (PWild (PVar "answer")) (EVar "answer"))
(DTypeSig true "pFileOpenRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileOpenRead" ((PCon "VString" (PVar "path"))) (EApp (EApp (EVar "streamResult") (EVar "VInt")) (EApp (EVar "fileOpenReadRaw") (EVar "path"))))
(DFunDef false "pFileOpenRead" (PWild) (EApp (EVar "panic") (ELit (LString "fileOpenReadRaw: expected String"))))
(DTypeSig true "pFileOpenWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileOpenWrite" ((PCon "VString" (PVar "path"))) (EApp (EApp (EVar "streamResult") (EVar "VInt")) (EApp (EVar "fileOpenWriteRaw") (EVar "path"))))
(DFunDef false "pFileOpenWrite" (PWild) (EApp (EVar "panic") (ELit (LString "fileOpenWriteRaw: expected String"))))
(DTypeSig true "pFileOpenAppend" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileOpenAppend" ((PCon "VString" (PVar "path"))) (EApp (EApp (EVar "streamResult") (EVar "VInt")) (EApp (EVar "fileOpenAppendRaw") (EVar "path"))))
(DFunDef false "pFileOpenAppend" (PWild) (EApp (EVar "panic") (ELit (LString "fileOpenAppendRaw: expected String"))))
(DTypeSig true "pFileRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileRead" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VInt" (PVar "count"))) (EApp (EApp (EVar "streamResult") (EVar "vIntArray")) (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (EVar "count"))))
(DFunDef false "pFileRead" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileReadRaw: expected String Int Int"))))
(DTypeSig true "pFileWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileWrite" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PVar "value")) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EApp (EVar "unIntArray") (EVar "value")))))
(DFunDef false "pFileWrite" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileWriteRaw: expected String Int (Array Int)"))))
(DTypeSig true "pFileWriteBlock" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileWriteBlock" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VByteBlock" (PVar "b"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileWriteBlockRaw") (EVar "path")) (EVar "token")) (EApp (EVar "byteBlockFromIntArray") (EVar "b")))))
(DFunDef false "pFileWriteBlock" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileWriteBlockRaw: expected String Int ByteBlock"))))
(DTypeSig true "pFileSeekRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileSeekRead" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VInt" (PVar "offset"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileSeekReadRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))
(DFunDef false "pFileSeekRead" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileSeekReadRaw: expected String Int Int"))))
(DTypeSig true "pFileSeekWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileSeekWrite" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VInt" (PVar "offset"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileSeekWriteRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))
(DFunDef false "pFileSeekWrite" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileSeekWriteRaw: expected String Int Int"))))
(DTypeSig true "pFileCloseRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFileCloseRead" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EVar "fileCloseReadRaw") (EVar "path")) (EVar "token"))))
(DFunDef false "pFileCloseRead" (PWild PWild) (EApp (EVar "panic") (ELit (LString "fileCloseReadRaw: expected String Int"))))
(DTypeSig true "pFileCloseWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFileCloseWrite" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EVar "fileCloseWriteRaw") (EVar "path")) (EVar "token"))))
(DFunDef false "pFileCloseWrite" (PWild PWild) (EApp (EVar "panic") (ELit (LString "fileCloseWriteRaw: expected String Int"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "canonical_path") ((mem "resolveElement" false) (mem "formAdmits" false) (mem "canonPath" false))))
(DUse false (UseGroup ("eval" "confine") ((mem "fileBounds" false) (mem "holdsNul" false) (mem "nulMessage" false) (mem "Confined" true) (mem "confineFileBounds" false) (mem "confineCanonical" false) (mem "refusal" false))))
(DUse false (UseGroup ("eval" "file_place") ((mem "Leaf" true))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unString" false) (mem "vIntArray" false) (mem "unIntArray" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "asEvaluator" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "allList" false) (mem "isEmptyL" false))))
(DTypeSig false "einvalKind" (TyCon "Int"))
(DFunDef false "einvalKind" () (ELit (LInt 4)))
(DTypeSig false "notCapableKind" (TyCon "Int"))
(DFunDef false "notCapableKind" () (ELit (LInt 9)))
(DTypeSig false "nulStreamErr" (TyApp (TyCon "Value") (TyVar "e")))
(DFunDef false "nulStreamErr" () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "einvalKind")) (EApp (EVar "VString") (EVar "nulMessage")))))))
(DTypeSig false "streamResult" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyVar "a")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "streamResult" ((PVar "f") (PCon "Ok" (PVar "value"))) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "f") (EVar "value")))))
(DFunDef false "streamResult" (PWild (PCon "Err" (PTuple (PVar "kind") (PVar "message")))) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "kind")) (EApp (EVar "VString") (EVar "message")))))))
(DTypeSig false "streamConfined" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))))
(DFunDef false "streamConfined" ((PVar "write") (PCon "VList" (PVar "elems")) (PVar "path") (PVar "k")) (EIf (EApp (EVar "holdsNul") (EVar "path")) (EVar "nulStreamErr") (EApp (EApp (EVar "streamAnswer") (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "Followed")) (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "elems"))) (EApp (EVar "unString") (EVar "path")))) (EVar "k"))))
(DFunDef false "streamConfined" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "file stream: the granted authority is not a List"))))
(DTypeSig false "streamAnswer" (TyFun (TyCon "Confined") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "streamAnswer" ((PCon "Goes") (PVar "k")) (EApp (EVar "k") (ELit LUnit)))
(DFunDef false "streamAnswer" ((PCon "RefusedWith" (PVar "message")) PWild) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "notCapableKind")) (EApp (EVar "VString") (EVar "message")))))))
(DFunDef false "streamAnswer" ((PCon "FailsWith" (PVar "token") (PVar "said")) PWild) (EBlock (DoLet false false (PVar "kind") (EApp (EVar "fileErrorKind") (EVar "token"))) (DoLet false false (PVar "message") (EIf (EBinOp "==" (EVar "kind") (ELit (LInt 7))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))) (EVar "said"))) (DoExpr (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "kind")) (EApp (EVar "VString") (EVar "message")))))))))
(DTypeSig false "fileErrorKind" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "fileErrorKind" ((PLit (LString "ENOENT"))) (ELit (LInt 1)))
(DFunDef false "fileErrorKind" ((PLit (LString "EACCES"))) (ELit (LInt 2)))
(DFunDef false "fileErrorKind" ((PLit (LString "EPERM"))) (ELit (LInt 2)))
(DFunDef false "fileErrorKind" ((PLit (LString "EEXIST"))) (ELit (LInt 3)))
(DFunDef false "fileErrorKind" ((PLit (LString "EINVAL"))) (EVar "einvalKind"))
(DFunDef false "fileErrorKind" ((PLit (LString "EOVERFLOW"))) (EVar "einvalKind"))
(DFunDef false "fileErrorKind" ((PLit (LString "EISDIR"))) (ELit (LInt 5)))
(DFunDef false "fileErrorKind" ((PLit (LString "EBADF"))) (ELit (LInt 6)))
(DFunDef false "fileErrorKind" ((PLit (LString "ENOTDIR"))) (ELit (LInt 8)))
(DFunDef false "fileErrorKind" (PWild) (ELit (LInt 7)))
(DTypeSig false "streamPaths" (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "streamPaths" () (EApp (EVar "HM.new") (ELit LUnit)))
(DTypeSig true "grantedOpen" (TyFun (TyCon "Bool") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "grantedOpen" ((PVar "write") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EVar "streamConfined") (EVar "write")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EVar "openedStream") (EVar "a")) (EApp (EVar "f") (EVar "a"))))))))))
(DTypeSig false "openedStream" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "openedStream" ((PVar "path") (PAs "opened" (PCon "VCon" (PLit (LString "Ok")) (PList (PCon "VInt" (PVar "token")))))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "unString") (EVar "path"))) (DoLet false false (PVar "canonical") (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "text"))))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "token")) (ETuple (EVar "text") (EVar "canonical"))) (EVar "streamPaths"))) (DoExpr (EVar "opened"))))
(DFunDef false "openedStream" (PWild (PVar "refused")) (EVar "refused"))
(DTypeSig true "grantedStream" (TyFun (TyCon "Bool") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "grantedStream" ((PVar "write") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EIf (EApp (EVar "not") (EApp (EVar "streamIsOpen") (EVar "b"))) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")) (EApp (EApp (EApp (EApp (EVar "streamNamed") (EVar "write")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EVar "streamAnswer") (EApp (EVar "refusal") (EApp (EApp (EApp (EVar "openedOutside") (EVar "write")) (EVar "g")) (EVar "b")))) (ELam (PWild) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c"))))))))))))))))
(DTypeSig false "streamNamed" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))))
(DFunDef false "streamNamed" ((PVar "write") (PCon "VList" (PVar "elems")) (PVar "path") (PVar "k")) (EIf (EApp (EVar "holdsNul") (EVar "path")) (EVar "nulStreamErr") (EBlock (DoLet false false (PVar "named") (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "unString") (EVar "path"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "text")) (EVar "write")) (EVar "Followed")) (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "elems"))) (EVar "text"))))))) (DoExpr (EApp (EApp (EVar "streamAnswer") (EApp (EVar "refusal") (EVar "named"))) (EVar "k"))))))
(DFunDef false "streamNamed" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "file stream: the granted authority is not a List"))))
(DTypeSig false "streamIsOpen" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyCon "Bool")))
(DFunDef false "streamIsOpen" ((PCon "VInt" (PVar "token"))) (EApp (EApp (EVar "HM.has") (EVar "token")) (EVar "streamPaths")))
(DFunDef false "streamIsOpen" (PWild) (EVar "True"))
(DTypeSig false "openedOutside" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "openedOutside" ((PVar "write") (PCon "VList" (PVar "elems")) (PCon "VInt" (PVar "token"))) (EMatch (EApp (EApp (EVar "HM.get") (EVar "token")) (EVar "streamPaths")) (arm (PCon "Some" (PTuple (PVar "path") (PCon "Some" (PVar "canon")))) ((GBool (EApp (EVar "not") (EApp (EApp (EApp (EVar "canonAdmitted") (EVar "write")) (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "elems"))) (EVar "canon"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is outside the granted authority"))))) (arm PWild () (EVar "None"))))
(DFunDef false "openedOutside" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "canonAdmitted" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Bool"))))))
(DFunDef false "canonAdmitted" ((PVar "write") (PVar "grant") (PVar "canon")) (EBlock (DoLet false false (PVar "forms") (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EApp (EMethodRef "map") (EApp (EVar "resolveElement") (EVar "False"))) (EVar "grant"))))) (DoLet false true (PVar "admitted") (ELam ((PVar "held")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "held")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "formAdmits") (EVar "False")) (EVar "canon"))) (EVar "held"))))) (DoExpr (EBinOp "&&" (EApp (EVar "admitted") (EVar "forms")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "mode") PWild (PVar "held") PWild)) (EBinOp "||" (EBinOp "/=" (EVar "mode") (EVar "write")) (EApp (EVar "admitted") (EVar "held"))))) (EFieldAccess (EVar "fileBounds") "value"))))))
(DTypeSig true "grantedStreamClose" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedStreamClose" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam (PWild) (EApp (EApp (EVar "closedStream") (EVar "b")) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b"))))))))))
(DTypeSig false "closedStream" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "closedStream" ((PCon "VInt" (PVar "token")) (PAs "closed" (PCon "VCon" (PLit (LString "Ok")) PWild))) (EBlock (DoExpr (EApp (EApp (EVar "HM.deleteInPlace") (EVar "token")) (EVar "streamPaths"))) (DoExpr (EVar "closed"))))
(DFunDef false "closedStream" (PWild (PVar "answer")) (EVar "answer"))
(DTypeSig true "pFileOpenRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileOpenRead" ((PCon "VString" (PVar "path"))) (EApp (EApp (EVar "streamResult") (EVar "VInt")) (EApp (EVar "fileOpenReadRaw") (EVar "path"))))
(DFunDef false "pFileOpenRead" (PWild) (EApp (EVar "panic") (ELit (LString "fileOpenReadRaw: expected String"))))
(DTypeSig true "pFileOpenWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileOpenWrite" ((PCon "VString" (PVar "path"))) (EApp (EApp (EVar "streamResult") (EVar "VInt")) (EApp (EVar "fileOpenWriteRaw") (EVar "path"))))
(DFunDef false "pFileOpenWrite" (PWild) (EApp (EVar "panic") (ELit (LString "fileOpenWriteRaw: expected String"))))
(DTypeSig true "pFileOpenAppend" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileOpenAppend" ((PCon "VString" (PVar "path"))) (EApp (EApp (EVar "streamResult") (EVar "VInt")) (EApp (EVar "fileOpenAppendRaw") (EVar "path"))))
(DFunDef false "pFileOpenAppend" (PWild) (EApp (EVar "panic") (ELit (LString "fileOpenAppendRaw: expected String"))))
(DTypeSig true "pFileRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileRead" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VInt" (PVar "count"))) (EApp (EApp (EVar "streamResult") (EVar "vIntArray")) (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (EDictApp "count"))))
(DFunDef false "pFileRead" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileReadRaw: expected String Int Int"))))
(DTypeSig true "pFileWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileWrite" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PVar "value")) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EApp (EVar "unIntArray") (EVar "value")))))
(DFunDef false "pFileWrite" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileWriteRaw: expected String Int (Array Int)"))))
(DTypeSig true "pFileWriteBlock" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileWriteBlock" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VByteBlock" (PVar "b"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileWriteBlockRaw") (EVar "path")) (EVar "token")) (EApp (EVar "byteBlockFromIntArray") (EVar "b")))))
(DFunDef false "pFileWriteBlock" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileWriteBlockRaw: expected String Int ByteBlock"))))
(DTypeSig true "pFileSeekRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileSeekRead" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VInt" (PVar "offset"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileSeekReadRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))
(DFunDef false "pFileSeekRead" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileSeekReadRaw: expected String Int Int"))))
(DTypeSig true "pFileSeekWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pFileSeekWrite" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token")) (PCon "VInt" (PVar "offset"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EApp (EVar "fileSeekWriteRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))
(DFunDef false "pFileSeekWrite" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "fileSeekWriteRaw: expected String Int Int"))))
(DTypeSig true "pFileCloseRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFileCloseRead" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EVar "fileCloseReadRaw") (EVar "path")) (EVar "token"))))
(DFunDef false "pFileCloseRead" (PWild PWild) (EApp (EVar "panic") (ELit (LString "fileCloseReadRaw: expected String Int"))))
(DTypeSig true "pFileCloseWrite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFileCloseWrite" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "token"))) (EApp (EApp (EVar "streamResult") (ELam (PWild) (EVar "VUnit"))) (EApp (EApp (EVar "fileCloseWriteRaw") (EVar "path")) (EVar "token"))))
(DFunDef false "pFileCloseWrite" (PWild PWild) (EApp (EVar "panic") (ELit (LString "fileCloseWriteRaw: expected String Int"))))
