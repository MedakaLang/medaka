# META
source_lines=376
stages=DESUGAR,MARK
# SOURCE
-- A file extern runs only inside its call's grant and the bounds in force: the
-- bounds a program enters, the check of a path against both, and the forms that wrap
-- an extern in the check.

import eval.abort.{runtimePanic}
import eval.canonical_path.{
  confinePath, confineForms, ElementForm(..), patternForm, canonPath
}
import eval.expr.{apply}
import eval.file_place.{
  Leaf(..), Held(..), Said(..), Authority(..), Judged(..), Spelt(..),
  endsInName, heldElement, heldWithin, judge, spelt, walkStopped, writtenText
}
import eval.marshal.{tokenErr, unString}
import eval.performed_log.{asEvaluator}
import eval.value.{Value(..)}
import support.diag_codes.{DiagCode(..)}
import support.util.{joinWith, isEmptyL, isNonEmptyL}

-- A file extern whose path is an authority takes, after its value arguments,
-- the authority granted for each path (EFFECTS-SEMANTICS §8), and refuses a
-- path that authority does not admit before it touches the file system.
export
granted1 : Bool -> Confine -> (Value <IO> -> <IO> Value <IO>) -> Value <IO>
granted1 write mode f =
  VPrim (a => VPrim (g => confined write mode g a (_ => f a)))

export
granted2 : (Value <IO> -> Value <IO> -> <IO> Value <IO>) -> Value <IO>
granted2 f =
  VPrim (a => VPrim (b => VPrim (g => confined True Follow g a (_ => f a b))))

export
granted3 : (Value <IO> -> Value <IO> -> Value <IO> -> <IO> Value <IO>) ->
  Value <IO>
granted3 f = VPrim
  (a => VPrim (b => VPrim (c => VPrim (g => confined True Follow g a (_ =>
    f a b c)))))

-- `rename` names two paths, so it takes two grants, and each path is refused
-- against its own.
export
grantedPair : (Value <IO> -> Value <IO> -> <IO> Value <IO>) -> Value <IO>
grantedPair f = VPrim (a => VPrim (b => VPrim (ga => VPrim (gb =>
  if holdsNul b then
    nulRefused Entry
  else
    confined True Entry ga a (_ => confined True Entry gb b (_ => f a b))))))

export
grantedCopy : (Value <IO> -> Value <IO> -> <IO> Value <IO>) -> Value <IO>
grantedCopy f = VPrim
  (src => VPrim (dst => VPrim (srcGrant => VPrim (dstGrant =>
    if holdsNul dst then
      nulRefused Follow
    else
      confined False Follow srcGrant src (_ => match dstGrant
        VList grants =>
          match (confineFileBounds
            True
            Followed
            (map unString grants)
            (unString dst))
            Goes => f src dst
            RefusedWith msg => refusedCopy src (tokenErr "ENOTCAPABLE" msg)
            FailsWith token said =>
              refusedCopy src (tokenErr token "\{unString dst}: \{said}")
        _ => panic "file extern: the granted authority is not a List")))))

-- A copy whose destination is not written answers [answer], unless the
-- source cannot be read: the runtime opens the source first.
refusedCopy : Value <IO> -> Value <IO> -> <IO> Value <IO>
refusedCopy (VString src) answer = match hashFile src
  Err err => VCon "Err" [VString err]
  Ok _ => answer
refusedCopy _ _ = panic "copyFileRaw: expected String String"

-- How a file extern resolves its path and reports a refusal: through the last
-- component or at the entry itself, as an `Err` or as a panic.  `Entry` is a
-- call that makes, removes or moves an entry (`confineEntry`); `Inspect` one
-- that looks at an entry, or at what the path leads to when it does not end in
-- a name.
public export data Confine = Follow | Entry | Inspect | Presence Bool

-- The bounds in force, innermost first: whether each bounds writes, its
-- elements as written, and the files those named when it was entered, as a
-- canonical form compares them and as a place is found under them.  It keeps
-- naming them, so that a link put at one of the names afterwards does not move
-- the bound.
export
fileBounds : Ref (List (Bool, List String, List ElementForm, List Held))
fileBounds = Ref []

-- The working directory by its canonical path, which is how the native
-- runtime reads it.
workingDir : Unit -> <FileRead | e> Option String
workingDir _ = toOption (canonicalizePath ".")

-- Entering a bound that is already in force changes nothing: it keeps the
-- forms it was entered with (EFFECTS-SEMANTICS §2.3).
export
scopedFileBound : Bool -> Value <IO>
scopedFileBound write = VPrim (g => VPrim (thunk =>
  let saved = fileBounds.value
  let grant = match g
    VList elems => map unString elems
    _ => panic "file bound: the authority is not a List"
  if any ((w, held, _, _) => w == write && held == grant) saved then
    apply thunk VUnit
  else
    let around =
      filterMap
        ((w, elems, _, held) =>
          if w == write && isNonEmptyL elems then Some held else None)
        saved
    let fix element =
      heldWithin write around (heldElement canonPath (workingDir ()) element)
    let held = asEvaluator (_ => map fix grant)
    fileBounds := (write, grant, map (formOf write) held, held) :: saved
    let result = apply thunk VUnit
    fileBounds := saved
    result))

-- An element as a canonical form is compared with it (`mdk_file_bound_admits`):
-- a read under a bound is admitted at the place an element that led to nothing
-- through a link pointed at when it was fixed.
formOf : Bool -> Held -> ElementForm
formOf _ HeldAll = AdmitsAll
formOf write (HeldExact _ followed named pointed) =
  ExactForm followed named (if write then None else pointed)
formOf _ (HeldPattern _ (Some dir) stem _) = patternForm dir stem
formOf False (HeldPattern _ None stem (Some dir)) = patternForm dir stem
formOf _ (HeldPattern _ None _ _) = PatternForm None None

confined : Bool ->
  Confine ->
  Value <IO> ->
  Value <IO> ->
  (Unit -> <IO> Value <IO>) ->
  <IO> Value <IO>
confined write mode (VList elems) path k =
  if holdsNul path then nulRefused mode else confinedBy write mode elems path k
confined _ _ _ _ _ = panic "file extern: the granted authority is not a List"

-- A path holding a NUL names one file to the grant check and another to the
-- file system call, which stops at the NUL, so every path entry refuses it
-- before judging the grant, as `mdk_name_has_nul` has the runtime do;
-- `fileExists` answers False.
export
holdsNul : Value e -> Bool
holdsNul (VString s) = isSome (stringIndexOf "\0" s)
holdsNul _ = False

export
nulMessage : String
nulMessage = "Invalid argument"

nulRefused : Confine -> Value e
nulRefused (Presence _) = VBool False
nulRefused _ = tokenErr "EINVAL" nulMessage

confinedBy : Bool ->
  Confine ->
  List (Value <IO>) ->
  Value <IO> ->
  (Unit -> <IO> Value <IO>) ->
  <IO> Value <IO>
confinedBy write mode elems path k =
  let name = unString path
  let grant = map unString elems
  let verdict = match mode
    Entry => confineEntry write grant name
    Inspect => confineFileBounds write (leafOf (endsInName name)) grant name
    Presence True =>
      confineFileBounds write (leafOf (endsInName name)) grant name
    _ => confineFileBounds write Followed grant name
  match verdict
    Goes => k ()
    RefusedWith msg => match mode
      Presence _ => runtimePanic EPanic msg
      _ => tokenErr "ENOTCAPABLE" msg
    -- Nothing is found by a path the host could not walk.
    FailsWith token said => match mode
      Presence _ => VBool False
      _ => tokenErr token "\{unString path}: \{said}"

leafOf : Bool -> Leaf
leafOf True = AsEntry
leafOf False = Followed

-- What the check says of a file call: it goes on, it is refused with a
-- message, or it fails with the host's own token and what the host says.
public export data Confined =
  | Goes
  | RefusedWith String
  | FailsWith String String

export
confineFileBounds : Bool ->
  Leaf ->
  List String ->
  String ->
  <FileRead, FileWrite | e> Confined
confineFileBounds write leaf grant path = asEvaluator
  (_ =>
    let asked = authorities write grant
    -- With no grant and no bound of the call's kind, nothing judges the call.
    if isEmptyL asked then
      Goes
    else
      confinedAs write leaf grant path (judge path leaf write asked))

-- `mdk_stream_name_judged`: the name of an open stream.  Its file is held, so a
-- name that leads to no file ends no stream: such a name, one the walk admits
-- and one that is its own canonical form are judged by that form.  Any other
-- is judged by the walk first, which that form cannot stand for.
export
confineStream : Bool ->
  List String ->
  String ->
  <FileRead, FileWrite | e> Confined
confineStream write grant path = asEvaluator (_ =>
  let form = canonPath False path
  let linkless = isSome form && form == writtenText (workingDir ()) path
  let asked = if linkless then [] else authorities write grant
  match if isEmptyL asked then Plain else judge path Followed write asked
    Refused elems why => RefusedWith (refusalText path elems why)
    HostFailed token said if not (walkStopped token) => FailsWith token said
    _ => refusal (confineCanonical path write Followed grant path))

-- What `judge` said of `path`, or of a part of it, as the call's answer.
confinedAs : Bool ->
  Leaf ->
  List String ->
  String ->
  Judged ->
  <FileRead | e> Confined
confinedAs _ _ _ _ Admitted = Goes
confinedAs _ _ _ _ Plain = Goes
confinedAs write leaf grant path ByCanonical =
  refusal (confineCanonical path write leaf grant path)
confinedAs _ _ _ path (Refused elems why) =
  RefusedWith (refusalText path elems why)
confinedAs _ _ _ _ (HostFailed token said) = FailsWith token said

-- `mdk_entry_take`: a call on an entry.  A path that ends in a name is judged
-- as an entry.  One that ends in `/` after a name is judged twice: as written,
-- by what it leads to, which is where a host that follows a link before a `/`
-- acts; and, when that names a place, as the entry the path without its `/`
-- names, which is what Linux acts on.  A first judging that fails is the
-- call's failure: the walk giving up on a link does not show that the host
-- would, and the call is made by path.  Any other names a directory by itself
-- and is judged by what it leads to.  A path its canonical form judges is
-- judged twice in the same way (`canonicalEntry`).
confineEntry : Bool ->
  List String ->
  String ->
  <FileRead, FileWrite | e> Confined
confineEntry write grant path = match spelt path
  SpeltName => confineFileBounds write AsEntry grant path
  SpeltDots => confineFileBounds write Followed grant path
  SpeltSlash stem => asEvaluator (_ =>
    let asked = authorities write grant
    if isEmptyL asked then
      Goes
    else
      let judged = match judge path AsEntry write asked
        Admitted => judge stem AsEntry write asked
        first => first
      match judged
        ByCanonical => refusal (canonicalEntry write grant path stem)
        other => confinedAs write AsEntry grant path other)

-- `mdk_entry_hold` after `mdk_confine_canonical`, for a path that ends in `/`
-- after a name: the path as written is judged by its canonical form, and then
-- the entry [stem] names, which is what the call is made on.  A refusal names
-- the path.
canonicalEntry : Bool ->
  List String ->
  String ->
  String ->
  <FileRead | e> Option String
canonicalEntry write grant path stem =
  match confineCanonical path write AsEntry grant path
    Some msg => Some msg
    None => confineCanonical path write AsEntry grant stem

-- The call's own grant, its elements read now, and then the bounds of the
-- kind from the innermost out: the order `mdk_judge` asks them in.
authorities : Bool -> List String -> <FileRead | e> List Authority
authorities write grant =
  let cwd = workingDir ()
  let own =
    if isEmptyL grant then
      []
    else
      [Authority grant (map (heldElement canonPath cwd) grant) True]
  let bounds =
    filterMap
      ((mode, elems, _, held) =>
        if mode == write && isNonEmptyL elems then
          Some (Authority elems held False)
        else
          None)
      fileBounds.value
  own ++ bounds

refusalText : String -> List String -> Said -> String
refusalText path elems why =
  let grant = joinWith ", " (map (s => "\"\{s}\"") elems)
  let unresolved =
    "\{path} cannot be resolved to a real path, so the granted authority [\{grant}] cannot admit it"
  match why
    Dangling => unresolved
    Unresolved => unresolved
    Inexact =>
      "\{path} resolves through a name that is not UTF-8 or holds U+FFFD, which `--engine eval` cannot compare, so the granted authority [\{grant}] cannot admit it"
    _ => "\{path} is outside the granted authority [\{grant}]"

-- `mdk_confine_canonical`: a path under /proc, or one of the names /dev has
-- for the process's own descriptors, is judged by its canonical form.  A
-- refusal names [shown]: the call's own path, of which [path] can be a part.
-- It is the refusal of the outermost authority that refuses, for the reason the
-- runtime states.
confineCanonical : String ->
  Bool ->
  Leaf ->
  List String ->
  String ->
  <FileRead | e> Option String
confineCanonical shown write leaf grant path =
  let own =
    if isEmptyL grant then
      None
    else
      confinePath shown (leaf == AsEntry) grant path
  confineEnclosing shown write leaf path own fileBounds.value

confineEnclosing : String ->
  Bool ->
  Leaf ->
  String ->
  Option String ->
  List (Bool, List String, List ElementForm, List Held) ->
  <FileRead | e> Option String
confineEnclosing shown write leaf path own modes = go own modes
  where
    go refused [] = refused
    go refused ((mode, grant, forms, _) :: rest) =
      if mode /= write || isEmptyL grant then
        go refused rest
      else match confineForms shown (leaf == AsEntry) grant forms path
        None => go refused rest
        said => go said rest

export
refusal : Option String -> Confined
refusal (Some message) = RefusedWith message
refusal None = Goes

export
grantedEntry2 : Confine ->
  (Value <IO> -> Value <IO> -> <IO> Value <IO>) ->
  Value <IO>
grantedEntry2 mode f = VPrim
  (path => VPrim (kind => VPrim (grant => confined True mode grant path (_ =>
    f path kind))))

-- `createSymlink` names its one authority second, after the target text.
export
grantedLink : (Value <IO> -> Value <IO> -> <IO> Value <IO>) -> Value <IO>
grantedLink f = VPrim (target => VPrim (path => VPrim (grant =>
  if holdsNul target then
    nulRefused Entry
  else
    confined True Entry grant path (_ => f target path))))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "canonical_path") ((mem "confinePath" false) (mem "confineForms" false) (mem "ElementForm" true) (mem "patternForm" false) (mem "canonPath" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "apply" false))))
(DUse false (UseGroup ("eval" "file_place") ((mem "Leaf" true) (mem "Held" true) (mem "Said" true) (mem "Authority" true) (mem "Judged" true) (mem "Spelt" true) (mem "endsInName" false) (mem "heldElement" false) (mem "heldWithin" false) (mem "judge" false) (mem "spelt" false) (mem "walkStopped" false) (mem "writtenText" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "tokenErr" false) (mem "unString" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "asEvaluator" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DTypeSig true "granted1" (TyFun (TyCon "Bool") (TyFun (TyCon "Confine") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "granted1" ((PVar "write") (PVar "mode") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "write")) (EVar "mode")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EVar "f") (EVar "a")))))))))
(DTypeSig true "granted2" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "granted2" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Follow")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")))))))))))
(DTypeSig true "granted3" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "granted3" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Follow")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")))))))))))))
(DTypeSig true "grantedPair" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedPair" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "ga")) (EApp (EVar "VPrim") (ELam ((PVar "gb")) (EIf (EApp (EVar "holdsNul") (EVar "b")) (EApp (EVar "nulRefused") (EVar "Entry")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Entry")) (EVar "ga")) (EVar "a")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Entry")) (EVar "gb")) (EVar "b")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b"))))))))))))))))
(DTypeSig true "grantedCopy" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedCopy" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "src")) (EApp (EVar "VPrim") (ELam ((PVar "dst")) (EApp (EVar "VPrim") (ELam ((PVar "srcGrant")) (EApp (EVar "VPrim") (ELam ((PVar "dstGrant")) (EIf (EApp (EVar "holdsNul") (EVar "dst")) (EApp (EVar "nulRefused") (EVar "Follow")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "False")) (EVar "Follow")) (EVar "srcGrant")) (EVar "src")) (ELam (PWild) (EMatch (EVar "dstGrant") (arm (PCon "VList" (PVar "grants")) () (EMatch (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "True")) (EVar "Followed")) (EApp (EApp (EVar "map") (EVar "unString")) (EVar "grants"))) (EApp (EVar "unString") (EVar "dst"))) (arm (PCon "Goes") () (EApp (EApp (EVar "f") (EVar "src")) (EVar "dst"))) (arm (PCon "RefusedWith" (PVar "msg")) () (EApp (EApp (EVar "refusedCopy") (EVar "src")) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOTCAPABLE"))) (EVar "msg")))) (arm (PCon "FailsWith" (PVar "token") (PVar "said")) () (EApp (EApp (EVar "refusedCopy") (EVar "src")) (EApp (EApp (EVar "tokenErr") (EVar "token")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unString") (EVar "dst")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "file extern: the granted authority is not a List")))))))))))))))))
(DTypeSig false "refusedCopy" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "refusedCopy" ((PCon "VString" (PVar "src")) (PVar "answer")) (EMatch (EApp (EVar "hashFile") (EVar "src")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "err"))))) (arm (PCon "Ok" PWild) () (EVar "answer"))))
(DFunDef false "refusedCopy" (PWild PWild) (EApp (EVar "panic") (ELit (LString "copyFileRaw: expected String String"))))
(DData Public "Confine" () ((variant "Follow" (ConPos)) (variant "Entry" (ConPos)) (variant "Inspect" (ConPos)) (variant "Presence" (ConPos (TyCon "Bool")))) ())
(DTypeSig true "fileBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ElementForm")) (TyApp (TyCon "List") (TyCon "Held"))))))
(DFunDef false "fileBounds" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "workingDir" (TyFun (TyCon "Unit") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "workingDir" (PWild) (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (ELit (LString ".")))))
(DTypeSig true "scopedFileBound" (TyFun (TyCon "Bool") (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "scopedFileBound" ((PVar "write")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EVar "VPrim") (ELam ((PVar "thunk")) (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EVar "fileBounds") "value")) (DoLet false false (PVar "grant") (EMatch (EVar "g") (arm (PCon "VList" (PVar "elems")) () (EApp (EApp (EVar "map") (EVar "unString")) (EVar "elems"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "file bound: the authority is not a List")))))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "w") (PVar "held") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "w") (EVar "write")) (EBinOp "==" (EVar "held") (EVar "grant"))))) (EVar "saved")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit")) (EBlock (DoLet false false (PVar "around") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "w") (PVar "elems") PWild (PVar "held"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "w") (EVar "write")) (EApp (EVar "isNonEmptyL") (EVar "elems"))) (EApp (EVar "Some") (EVar "held")) (EVar "None")))) (EVar "saved"))) (DoLet false true (PVar "fix") (ELam ((PVar "element")) (EApp (EApp (EApp (EVar "heldWithin") (EVar "write")) (EVar "around")) (EApp (EApp (EApp (EVar "heldElement") (EVar "canonPath")) (EApp (EVar "workingDir") (ELit LUnit))) (EVar "element"))))) (DoLet false false (PVar "held") (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EApp (EVar "map") (EVar "fix")) (EVar "grant"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fileBounds")) (EBinOp "::" (ETuple (EVar "write") (EVar "grant") (EApp (EApp (EVar "map") (EApp (EVar "formOf") (EVar "write"))) (EVar "held")) (EVar "held")) (EVar "saved")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fileBounds")) (EVar "saved"))) (DoExpr (EVar "result")))))))))))
(DTypeSig false "formOf" (TyFun (TyCon "Bool") (TyFun (TyCon "Held") (TyCon "ElementForm"))))
(DFunDef false "formOf" (PWild (PCon "HeldAll")) (EVar "AdmitsAll"))
(DFunDef false "formOf" ((PVar "write") (PCon "HeldExact" PWild (PVar "followed") (PVar "named") (PVar "pointed"))) (EApp (EApp (EApp (EVar "ExactForm") (EVar "followed")) (EVar "named")) (EIf (EVar "write") (EVar "None") (EVar "pointed"))))
(DFunDef false "formOf" (PWild (PCon "HeldPattern" PWild (PCon "Some" (PVar "dir")) (PVar "stem") PWild)) (EApp (EApp (EVar "patternForm") (EVar "dir")) (EVar "stem")))
(DFunDef false "formOf" ((PCon "False") (PCon "HeldPattern" PWild (PCon "None") (PVar "stem") (PCon "Some" (PVar "dir")))) (EApp (EApp (EVar "patternForm") (EVar "dir")) (EVar "stem")))
(DFunDef false "formOf" (PWild (PCon "HeldPattern" PWild (PCon "None") PWild PWild)) (EApp (EApp (EVar "PatternForm") (EVar "None")) (EVar "None")))
(DTypeSig false "confined" (TyFun (TyCon "Bool") (TyFun (TyCon "Confine") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))))))
(DFunDef false "confined" ((PVar "write") (PVar "mode") (PCon "VList" (PVar "elems")) (PVar "path") (PVar "k")) (EIf (EApp (EVar "holdsNul") (EVar "path")) (EApp (EVar "nulRefused") (EVar "mode")) (EApp (EApp (EApp (EApp (EApp (EVar "confinedBy") (EVar "write")) (EVar "mode")) (EVar "elems")) (EVar "path")) (EVar "k"))))
(DFunDef false "confined" (PWild PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "file extern: the granted authority is not a List"))))
(DTypeSig true "holdsNul" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "holdsNul" ((PCon "VString" (PVar "s"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\0"))) (EVar "s"))))
(DFunDef false "holdsNul" (PWild) (EVar "False"))
(DTypeSig true "nulMessage" (TyCon "String"))
(DFunDef false "nulMessage" () (ELit (LString "Invalid argument")))
(DTypeSig false "nulRefused" (TyFun (TyCon "Confine") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "nulRefused" ((PCon "Presence" PWild)) (EApp (EVar "VBool") (EVar "False")))
(DFunDef false "nulRefused" (PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "EINVAL"))) (EVar "nulMessage")))
(DTypeSig false "confinedBy" (TyFun (TyCon "Bool") (TyFun (TyCon "Confine") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))))))
(DFunDef false "confinedBy" ((PVar "write") (PVar "mode") (PVar "elems") (PVar "path") (PVar "k")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "unString") (EVar "path"))) (DoLet false false (PVar "grant") (EApp (EApp (EVar "map") (EVar "unString")) (EVar "elems"))) (DoLet false false (PVar "verdict") (EMatch (EVar "mode") (arm (PCon "Entry") () (EApp (EApp (EApp (EVar "confineEntry") (EVar "write")) (EVar "grant")) (EVar "name"))) (arm (PCon "Inspect") () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EApp (EVar "leafOf") (EApp (EVar "endsInName") (EVar "name")))) (EVar "grant")) (EVar "name"))) (arm (PCon "Presence" (PCon "True")) () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EApp (EVar "leafOf") (EApp (EVar "endsInName") (EVar "name")))) (EVar "grant")) (EVar "name"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "Followed")) (EVar "grant")) (EVar "name"))))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "Goes") () (EApp (EVar "k") (ELit LUnit))) (arm (PCon "RefusedWith" (PVar "msg")) () (EMatch (EVar "mode") (arm (PCon "Presence" PWild) () (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EVar "msg"))) (arm PWild () (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOTCAPABLE"))) (EVar "msg"))))) (arm (PCon "FailsWith" (PVar "token") (PVar "said")) () (EMatch (EVar "mode") (arm (PCon "Presence" PWild) () (EApp (EVar "VBool") (EVar "False"))) (arm PWild () (EApp (EApp (EVar "tokenErr") (EVar "token")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unString") (EVar "path")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))))))
(DTypeSig false "leafOf" (TyFun (TyCon "Bool") (TyCon "Leaf")))
(DFunDef false "leafOf" ((PCon "True")) (EVar "AsEntry"))
(DFunDef false "leafOf" ((PCon "False")) (EVar "Followed"))
(DData Public "Confined" () ((variant "Goes" (ConPos)) (variant "RefusedWith" (ConPos (TyCon "String"))) (variant "FailsWith" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "confineFileBounds" (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Confined")))))))
(DFunDef false "confineFileBounds" ((PVar "write") (PVar "leaf") (PVar "grant") (PVar "path")) (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "authorities") (EVar "write")) (EVar "grant"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "asked")) (EVar "Goes") (EApp (EApp (EApp (EApp (EApp (EVar "confinedAs") (EVar "write")) (EVar "leaf")) (EVar "grant")) (EVar "path")) (EApp (EApp (EApp (EApp (EVar "judge") (EVar "path")) (EVar "leaf")) (EVar "write")) (EVar "asked")))))))))
(DTypeSig true "confineStream" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Confined"))))))
(DFunDef false "confineStream" ((PVar "write") (PVar "grant") (PVar "path")) (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "form") (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "path"))) (DoLet false false (PVar "linkless") (EBinOp "&&" (EApp (EVar "isSome") (EVar "form")) (EBinOp "==" (EVar "form") (EApp (EApp (EVar "writtenText") (EApp (EVar "workingDir") (ELit LUnit))) (EVar "path"))))) (DoLet false false (PVar "asked") (EIf (EVar "linkless") (EListLit) (EApp (EApp (EVar "authorities") (EVar "write")) (EVar "grant")))) (DoExpr (EMatch (EIf (EApp (EVar "isEmptyL") (EVar "asked")) (EVar "Plain") (EApp (EApp (EApp (EApp (EVar "judge") (EVar "path")) (EVar "Followed")) (EVar "write")) (EVar "asked"))) (arm (PCon "Refused" (PVar "elems") (PVar "why")) () (EApp (EVar "RefusedWith") (EApp (EApp (EApp (EVar "refusalText") (EVar "path")) (EVar "elems")) (EVar "why")))) (arm (PCon "HostFailed" (PVar "token") (PVar "said")) ((GBool (EApp (EVar "not") (EApp (EVar "walkStopped") (EVar "token"))))) (EApp (EApp (EVar "FailsWith") (EVar "token")) (EVar "said"))) (arm PWild () (EApp (EVar "refusal") (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "Followed")) (EVar "grant")) (EVar "path"))))))))))
(DTypeSig false "confinedAs" (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Judged") (TyEffect ("FileRead") (Some "e") (TyCon "Confined"))))))))
(DFunDef false "confinedAs" (PWild PWild PWild PWild (PCon "Admitted")) (EVar "Goes"))
(DFunDef false "confinedAs" (PWild PWild PWild PWild (PCon "Plain")) (EVar "Goes"))
(DFunDef false "confinedAs" ((PVar "write") (PVar "leaf") (PVar "grant") (PVar "path") (PCon "ByCanonical")) (EApp (EVar "refusal") (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "leaf")) (EVar "grant")) (EVar "path"))))
(DFunDef false "confinedAs" (PWild PWild PWild (PVar "path") (PCon "Refused" (PVar "elems") (PVar "why"))) (EApp (EVar "RefusedWith") (EApp (EApp (EApp (EVar "refusalText") (EVar "path")) (EVar "elems")) (EVar "why"))))
(DFunDef false "confinedAs" (PWild PWild PWild PWild (PCon "HostFailed" (PVar "token") (PVar "said"))) (EApp (EApp (EVar "FailsWith") (EVar "token")) (EVar "said")))
(DTypeSig false "confineEntry" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Confined"))))))
(DFunDef false "confineEntry" ((PVar "write") (PVar "grant") (PVar "path")) (EMatch (EApp (EVar "spelt") (EVar "path")) (arm (PCon "SpeltName") () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "path"))) (arm (PCon "SpeltDots") () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "Followed")) (EVar "grant")) (EVar "path"))) (arm (PCon "SpeltSlash" (PVar "stem")) () (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "authorities") (EVar "write")) (EVar "grant"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "asked")) (EVar "Goes") (EBlock (DoLet false false (PVar "judged") (EMatch (EApp (EApp (EApp (EApp (EVar "judge") (EVar "path")) (EVar "AsEntry")) (EVar "write")) (EVar "asked")) (arm (PCon "Admitted") () (EApp (EApp (EApp (EApp (EVar "judge") (EVar "stem")) (EVar "AsEntry")) (EVar "write")) (EVar "asked"))) (arm (PVar "first") () (EVar "first")))) (DoExpr (EMatch (EVar "judged") (arm (PCon "ByCanonical") () (EApp (EVar "refusal") (EApp (EApp (EApp (EApp (EVar "canonicalEntry") (EVar "write")) (EVar "grant")) (EVar "path")) (EVar "stem")))) (arm (PVar "other") () (EApp (EApp (EApp (EApp (EApp (EVar "confinedAs") (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "path")) (EVar "other"))))))))))))))
(DTypeSig false "canonicalEntry" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "canonicalEntry" ((PVar "write") (PVar "grant") (PVar "path") (PVar "stem")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "path")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Some") (EVar "msg"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "stem")))))
(DTypeSig false "authorities" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "List") (TyCon "Authority"))))))
(DFunDef false "authorities" ((PVar "write") (PVar "grant")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "workingDir") (ELit LUnit))) (DoLet false false (PVar "own") (EIf (EApp (EVar "isEmptyL") (EVar "grant")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "Authority") (EVar "grant")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "heldElement") (EVar "canonPath")) (EVar "cwd"))) (EVar "grant"))) (EVar "True"))))) (DoLet false false (PVar "bounds") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mode") (PVar "elems") PWild (PVar "held"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (EVar "write")) (EApp (EVar "isNonEmptyL") (EVar "elems"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Authority") (EVar "elems")) (EVar "held")) (EVar "False"))) (EVar "None")))) (EFieldAccess (EVar "fileBounds") "value"))) (DoExpr (EBinOp "++" (EVar "own") (EVar "bounds")))))
(DTypeSig false "refusalText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Said") (TyCon "String")))))
(DFunDef false "refusalText" ((PVar "path") (PVar "elems") (PVar "why")) (EBlock (DoLet false false (PVar "grant") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\""))))) (EVar "elems")))) (DoLet false false (PVar "unresolved") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " cannot be resolved to a real path, so the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "] cannot admit it")))) (DoExpr (EMatch (EVar "why") (arm (PCon "Dangling") () (EVar "unresolved")) (arm (PCon "Unresolved") () (EVar "unresolved")) (arm (PCon "Inexact") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " resolves through a name that is not UTF-8 or holds U+FFFD, which `--engine eval` cannot compare, so the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "] cannot admit it")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is outside the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "]"))))))))
(DTypeSig false "confineCanonical" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "confineCanonical" ((PVar "shown") (PVar "write") (PVar "leaf") (PVar "grant") (PVar "path")) (EBlock (DoLet false false (PVar "own") (EIf (EApp (EVar "isEmptyL") (EVar "grant")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "confinePath") (EVar "shown")) (EBinOp "==" (EVar "leaf") (EVar "AsEntry"))) (EVar "grant")) (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "confineEnclosing") (EVar "shown")) (EVar "write")) (EVar "leaf")) (EVar "path")) (EVar "own")) (EFieldAccess (EVar "fileBounds") "value")))))
(DTypeSig false "confineEnclosing" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ElementForm")) (TyApp (TyCon "List") (TyCon "Held")))) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "confineEnclosing" ((PVar "shown") (PVar "write") (PVar "leaf") (PVar "path") (PVar "own") (PVar "modes")) (ELetGroup ((lgb "go" (clause ((PVar "refused") (PList)) (EVar "refused")) (clause ((PVar "refused") (PCons (PTuple (PVar "mode") (PVar "grant") (PVar "forms") PWild) (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "mode") (EVar "write")) (EApp (EVar "isEmptyL") (EVar "grant"))) (EApp (EApp (EVar "go") (EVar "refused")) (EVar "rest")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "confineForms") (EVar "shown")) (EBinOp "==" (EVar "leaf") (EVar "AsEntry"))) (EVar "grant")) (EVar "forms")) (EVar "path")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "refused")) (EVar "rest"))) (arm (PVar "said") () (EApp (EApp (EVar "go") (EVar "said")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "own")) (EVar "modes"))))
(DTypeSig true "refusal" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Confined")))
(DFunDef false "refusal" ((PCon "Some" (PVar "message"))) (EApp (EVar "RefusedWith") (EVar "message")))
(DFunDef false "refusal" ((PCon "None")) (EVar "Goes"))
(DTypeSig true "grantedEntry2" (TyFun (TyCon "Confine") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "grantedEntry2" ((PVar "mode") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "path")) (EApp (EVar "VPrim") (ELam ((PVar "kind")) (EApp (EVar "VPrim") (ELam ((PVar "grant")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "mode")) (EVar "grant")) (EVar "path")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "path")) (EVar "kind")))))))))))
(DTypeSig true "grantedLink" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedLink" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "target")) (EApp (EVar "VPrim") (ELam ((PVar "path")) (EApp (EVar "VPrim") (ELam ((PVar "grant")) (EIf (EApp (EVar "holdsNul") (EVar "target")) (EApp (EVar "nulRefused") (EVar "Entry")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Entry")) (EVar "grant")) (EVar "path")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "target")) (EVar "path"))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "canonical_path") ((mem "confinePath" false) (mem "confineForms" false) (mem "ElementForm" true) (mem "patternForm" false) (mem "canonPath" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "apply" false))))
(DUse false (UseGroup ("eval" "file_place") ((mem "Leaf" true) (mem "Held" true) (mem "Said" true) (mem "Authority" true) (mem "Judged" true) (mem "Spelt" true) (mem "endsInName" false) (mem "heldElement" false) (mem "heldWithin" false) (mem "judge" false) (mem "spelt" false) (mem "walkStopped" false) (mem "writtenText" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "tokenErr" false) (mem "unString" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "asEvaluator" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DTypeSig true "granted1" (TyFun (TyCon "Bool") (TyFun (TyCon "Confine") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "granted1" ((PVar "write") (PVar "mode") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "write")) (EVar "mode")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EVar "f") (EVar "a")))))))))
(DTypeSig true "granted2" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "granted2" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Follow")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")))))))))))
(DTypeSig true "granted3" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "granted3" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Follow")) (EVar "g")) (EVar "a")) (ELam (PWild) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")))))))))))))
(DTypeSig true "grantedPair" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedPair" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "ga")) (EApp (EVar "VPrim") (ELam ((PVar "gb")) (EIf (EApp (EVar "holdsNul") (EVar "b")) (EApp (EVar "nulRefused") (EVar "Entry")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Entry")) (EVar "ga")) (EVar "a")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Entry")) (EVar "gb")) (EVar "b")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b"))))))))))))))))
(DTypeSig true "grantedCopy" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedCopy" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "src")) (EApp (EVar "VPrim") (ELam ((PVar "dst")) (EApp (EVar "VPrim") (ELam ((PVar "srcGrant")) (EApp (EVar "VPrim") (ELam ((PVar "dstGrant")) (EIf (EApp (EVar "holdsNul") (EVar "dst")) (EApp (EVar "nulRefused") (EVar "Follow")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "False")) (EVar "Follow")) (EVar "srcGrant")) (EVar "src")) (ELam (PWild) (EMatch (EVar "dstGrant") (arm (PCon "VList" (PVar "grants")) () (EMatch (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "True")) (EVar "Followed")) (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "grants"))) (EApp (EVar "unString") (EVar "dst"))) (arm (PCon "Goes") () (EApp (EApp (EVar "f") (EVar "src")) (EVar "dst"))) (arm (PCon "RefusedWith" (PVar "msg")) () (EApp (EApp (EVar "refusedCopy") (EVar "src")) (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOTCAPABLE"))) (EVar "msg")))) (arm (PCon "FailsWith" (PVar "token") (PVar "said")) () (EApp (EApp (EVar "refusedCopy") (EVar "src")) (EApp (EApp (EVar "tokenErr") (EVar "token")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unString") (EVar "dst")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "file extern: the granted authority is not a List")))))))))))))))))
(DTypeSig false "refusedCopy" (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "refusedCopy" ((PCon "VString" (PVar "src")) (PVar "answer")) (EMatch (EApp (EVar "hashFile") (EVar "src")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "err"))))) (arm (PCon "Ok" PWild) () (EVar "answer"))))
(DFunDef false "refusedCopy" (PWild PWild) (EApp (EVar "panic") (ELit (LString "copyFileRaw: expected String String"))))
(DData Public "Confine" () ((variant "Follow" (ConPos)) (variant "Entry" (ConPos)) (variant "Inspect" (ConPos)) (variant "Presence" (ConPos (TyCon "Bool")))) ())
(DTypeSig true "fileBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ElementForm")) (TyApp (TyCon "List") (TyCon "Held"))))))
(DFunDef false "fileBounds" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "workingDir" (TyFun (TyCon "Unit") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "workingDir" (PWild) (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (ELit (LString ".")))))
(DTypeSig true "scopedFileBound" (TyFun (TyCon "Bool") (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "scopedFileBound" ((PVar "write")) (EApp (EVar "VPrim") (ELam ((PVar "g")) (EApp (EVar "VPrim") (ELam ((PVar "thunk")) (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EVar "fileBounds") "value")) (DoLet false false (PVar "grant") (EMatch (EVar "g") (arm (PCon "VList" (PVar "elems")) () (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "elems"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "file bound: the authority is not a List")))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "w") (PVar "held") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "w") (EVar "write")) (EBinOp "==" (EVar "held") (EVar "grant"))))) (EVar "saved")) (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit")) (EBlock (DoLet false false (PVar "around") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "w") (PVar "elems") PWild (PVar "held"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "w") (EVar "write")) (EApp (EVar "isNonEmptyL") (EVar "elems"))) (EApp (EVar "Some") (EVar "held")) (EVar "None")))) (EVar "saved"))) (DoLet false true (PVar "fix") (ELam ((PVar "element")) (EApp (EApp (EApp (EVar "heldWithin") (EVar "write")) (EVar "around")) (EApp (EApp (EApp (EVar "heldElement") (EVar "canonPath")) (EApp (EVar "workingDir") (ELit LUnit))) (EVar "element"))))) (DoLet false false (PVar "held") (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EApp (EMethodRef "map") (EVar "fix")) (EVar "grant"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fileBounds")) (EBinOp "::" (ETuple (EVar "write") (EVar "grant") (EApp (EApp (EMethodRef "map") (EApp (EVar "formOf") (EVar "write"))) (EVar "held")) (EVar "held")) (EVar "saved")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "apply") (EVar "thunk")) (EVar "VUnit"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fileBounds")) (EVar "saved"))) (DoExpr (EVar "result")))))))))))
(DTypeSig false "formOf" (TyFun (TyCon "Bool") (TyFun (TyCon "Held") (TyCon "ElementForm"))))
(DFunDef false "formOf" (PWild (PCon "HeldAll")) (EVar "AdmitsAll"))
(DFunDef false "formOf" ((PVar "write") (PCon "HeldExact" PWild (PVar "followed") (PVar "named") (PVar "pointed"))) (EApp (EApp (EApp (EVar "ExactForm") (EVar "followed")) (EVar "named")) (EIf (EVar "write") (EVar "None") (EVar "pointed"))))
(DFunDef false "formOf" (PWild (PCon "HeldPattern" PWild (PCon "Some" (PVar "dir")) (PVar "stem") PWild)) (EApp (EApp (EVar "patternForm") (EVar "dir")) (EVar "stem")))
(DFunDef false "formOf" ((PCon "False") (PCon "HeldPattern" PWild (PCon "None") (PVar "stem") (PCon "Some" (PVar "dir")))) (EApp (EApp (EVar "patternForm") (EVar "dir")) (EVar "stem")))
(DFunDef false "formOf" (PWild (PCon "HeldPattern" PWild (PCon "None") PWild PWild)) (EApp (EApp (EVar "PatternForm") (EVar "None")) (EVar "None")))
(DTypeSig false "confined" (TyFun (TyCon "Bool") (TyFun (TyCon "Confine") (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))))))
(DFunDef false "confined" ((PVar "write") (PVar "mode") (PCon "VList" (PVar "elems")) (PVar "path") (PVar "k")) (EIf (EApp (EVar "holdsNul") (EVar "path")) (EApp (EVar "nulRefused") (EVar "mode")) (EApp (EApp (EApp (EApp (EApp (EVar "confinedBy") (EVar "write")) (EVar "mode")) (EVar "elems")) (EVar "path")) (EVar "k"))))
(DFunDef false "confined" (PWild PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "file extern: the granted authority is not a List"))))
(DTypeSig true "holdsNul" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "holdsNul" ((PCon "VString" (PVar "s"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\0"))) (EVar "s"))))
(DFunDef false "holdsNul" (PWild) (EVar "False"))
(DTypeSig true "nulMessage" (TyCon "String"))
(DFunDef false "nulMessage" () (ELit (LString "Invalid argument")))
(DTypeSig false "nulRefused" (TyFun (TyCon "Confine") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "nulRefused" ((PCon "Presence" PWild)) (EApp (EVar "VBool") (EVar "False")))
(DFunDef false "nulRefused" (PWild) (EApp (EApp (EVar "tokenErr") (ELit (LString "EINVAL"))) (EVar "nulMessage")))
(DTypeSig false "confinedBy" (TyFun (TyCon "Bool") (TyFun (TyCon "Confine") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None)))))))))
(DFunDef false "confinedBy" ((PVar "write") (PVar "mode") (PVar "elems") (PVar "path") (PVar "k")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "unString") (EVar "path"))) (DoLet false false (PVar "grant") (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "elems"))) (DoLet false false (PVar "verdict") (EMatch (EVar "mode") (arm (PCon "Entry") () (EApp (EApp (EApp (EVar "confineEntry") (EVar "write")) (EVar "grant")) (EVar "name"))) (arm (PCon "Inspect") () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EApp (EVar "leafOf") (EApp (EVar "endsInName") (EVar "name")))) (EVar "grant")) (EVar "name"))) (arm (PCon "Presence" (PCon "True")) () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EApp (EVar "leafOf") (EApp (EVar "endsInName") (EVar "name")))) (EVar "grant")) (EVar "name"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "Followed")) (EVar "grant")) (EVar "name"))))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "Goes") () (EApp (EVar "k") (ELit LUnit))) (arm (PCon "RefusedWith" (PVar "msg")) () (EMatch (EVar "mode") (arm (PCon "Presence" PWild) () (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EVar "msg"))) (arm PWild () (EApp (EApp (EVar "tokenErr") (ELit (LString "ENOTCAPABLE"))) (EVar "msg"))))) (arm (PCon "FailsWith" (PVar "token") (PVar "said")) () (EMatch (EVar "mode") (arm (PCon "Presence" PWild) () (EApp (EVar "VBool") (EVar "False"))) (arm PWild () (EApp (EApp (EVar "tokenErr") (EVar "token")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unString") (EVar "path")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))))))
(DTypeSig false "leafOf" (TyFun (TyCon "Bool") (TyCon "Leaf")))
(DFunDef false "leafOf" ((PCon "True")) (EVar "AsEntry"))
(DFunDef false "leafOf" ((PCon "False")) (EVar "Followed"))
(DData Public "Confined" () ((variant "Goes" (ConPos)) (variant "RefusedWith" (ConPos (TyCon "String"))) (variant "FailsWith" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "confineFileBounds" (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Confined")))))))
(DFunDef false "confineFileBounds" ((PVar "write") (PVar "leaf") (PVar "grant") (PVar "path")) (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "authorities") (EVar "write")) (EVar "grant"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "asked")) (EVar "Goes") (EApp (EApp (EApp (EApp (EApp (EVar "confinedAs") (EVar "write")) (EVar "leaf")) (EVar "grant")) (EVar "path")) (EApp (EApp (EApp (EApp (EVar "judge") (EVar "path")) (EVar "leaf")) (EVar "write")) (EVar "asked")))))))))
(DTypeSig true "confineStream" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Confined"))))))
(DFunDef false "confineStream" ((PVar "write") (PVar "grant") (PVar "path")) (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "form") (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "path"))) (DoLet false false (PVar "linkless") (EBinOp "&&" (EApp (EVar "isSome") (EVar "form")) (EBinOp "==" (EVar "form") (EApp (EApp (EVar "writtenText") (EApp (EVar "workingDir") (ELit LUnit))) (EVar "path"))))) (DoLet false false (PVar "asked") (EIf (EVar "linkless") (EListLit) (EApp (EApp (EVar "authorities") (EVar "write")) (EVar "grant")))) (DoExpr (EMatch (EIf (EApp (EVar "isEmptyL") (EVar "asked")) (EVar "Plain") (EApp (EApp (EApp (EApp (EVar "judge") (EVar "path")) (EVar "Followed")) (EVar "write")) (EVar "asked"))) (arm (PCon "Refused" (PVar "elems") (PVar "why")) () (EApp (EVar "RefusedWith") (EApp (EApp (EApp (EVar "refusalText") (EVar "path")) (EVar "elems")) (EVar "why")))) (arm (PCon "HostFailed" (PVar "token") (PVar "said")) ((GBool (EApp (EVar "not") (EApp (EVar "walkStopped") (EVar "token"))))) (EApp (EApp (EVar "FailsWith") (EVar "token")) (EVar "said"))) (arm PWild () (EApp (EVar "refusal") (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "Followed")) (EVar "grant")) (EVar "path"))))))))))
(DTypeSig false "confinedAs" (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Judged") (TyEffect ("FileRead") (Some "e") (TyCon "Confined"))))))))
(DFunDef false "confinedAs" (PWild PWild PWild PWild (PCon "Admitted")) (EVar "Goes"))
(DFunDef false "confinedAs" (PWild PWild PWild PWild (PCon "Plain")) (EVar "Goes"))
(DFunDef false "confinedAs" ((PVar "write") (PVar "leaf") (PVar "grant") (PVar "path") (PCon "ByCanonical")) (EApp (EVar "refusal") (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "leaf")) (EVar "grant")) (EVar "path"))))
(DFunDef false "confinedAs" (PWild PWild PWild (PVar "path") (PCon "Refused" (PVar "elems") (PVar "why"))) (EApp (EVar "RefusedWith") (EApp (EApp (EApp (EVar "refusalText") (EVar "path")) (EVar "elems")) (EVar "why"))))
(DFunDef false "confinedAs" (PWild PWild PWild PWild (PCon "HostFailed" (PVar "token") (PVar "said"))) (EApp (EApp (EVar "FailsWith") (EVar "token")) (EVar "said")))
(DTypeSig false "confineEntry" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Confined"))))))
(DFunDef false "confineEntry" ((PVar "write") (PVar "grant") (PVar "path")) (EMatch (EApp (EVar "spelt") (EVar "path")) (arm (PCon "SpeltName") () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "path"))) (arm (PCon "SpeltDots") () (EApp (EApp (EApp (EApp (EVar "confineFileBounds") (EVar "write")) (EVar "Followed")) (EVar "grant")) (EVar "path"))) (arm (PCon "SpeltSlash" (PVar "stem")) () (EApp (EVar "asEvaluator") (ELam (PWild) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "authorities") (EVar "write")) (EVar "grant"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "asked")) (EVar "Goes") (EBlock (DoLet false false (PVar "judged") (EMatch (EApp (EApp (EApp (EApp (EVar "judge") (EVar "path")) (EVar "AsEntry")) (EVar "write")) (EVar "asked")) (arm (PCon "Admitted") () (EApp (EApp (EApp (EApp (EVar "judge") (EVar "stem")) (EVar "AsEntry")) (EVar "write")) (EVar "asked"))) (arm (PVar "first") () (EVar "first")))) (DoExpr (EMatch (EVar "judged") (arm (PCon "ByCanonical") () (EApp (EVar "refusal") (EApp (EApp (EApp (EApp (EVar "canonicalEntry") (EVar "write")) (EVar "grant")) (EVar "path")) (EVar "stem")))) (arm (PVar "other") () (EApp (EApp (EApp (EApp (EApp (EVar "confinedAs") (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "path")) (EVar "other"))))))))))))))
(DTypeSig false "canonicalEntry" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "canonicalEntry" ((PVar "write") (PVar "grant") (PVar "path") (PVar "stem")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "path")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Some") (EVar "msg"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "confineCanonical") (EVar "path")) (EVar "write")) (EVar "AsEntry")) (EVar "grant")) (EVar "stem")))))
(DTypeSig false "authorities" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "List") (TyCon "Authority"))))))
(DFunDef false "authorities" ((PVar "write") (PVar "grant")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "workingDir") (ELit LUnit))) (DoLet false false (PVar "own") (EIf (EApp (EVar "isEmptyL") (EVar "grant")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "Authority") (EVar "grant")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "heldElement") (EVar "canonPath")) (EVar "cwd"))) (EVar "grant"))) (EVar "True"))))) (DoLet false false (PVar "bounds") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mode") (PVar "elems") PWild (PVar "held"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (EVar "write")) (EApp (EVar "isNonEmptyL") (EVar "elems"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Authority") (EVar "elems")) (EVar "held")) (EVar "False"))) (EVar "None")))) (EFieldAccess (EVar "fileBounds") "value"))) (DoExpr (EBinOp "++" (EVar "own") (EVar "bounds")))))
(DTypeSig false "refusalText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Said") (TyCon "String")))))
(DFunDef false "refusalText" ((PVar "path") (PVar "elems") (PVar "why")) (EBlock (DoLet false false (PVar "grant") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\""))))) (EVar "elems")))) (DoLet false false (PVar "unresolved") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " cannot be resolved to a real path, so the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "] cannot admit it")))) (DoExpr (EMatch (EVar "why") (arm (PCon "Dangling") () (EVar "unresolved")) (arm (PCon "Unresolved") () (EVar "unresolved")) (arm (PCon "Inexact") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " resolves through a name that is not UTF-8 or holds U+FFFD, which `--engine eval` cannot compare, so the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "] cannot admit it")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is outside the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "]"))))))))
(DTypeSig false "confineCanonical" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "confineCanonical" ((PVar "shown") (PVar "write") (PVar "leaf") (PVar "grant") (PVar "path")) (EBlock (DoLet false false (PVar "own") (EIf (EApp (EVar "isEmptyL") (EVar "grant")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "confinePath") (EVar "shown")) (EBinOp "==" (EVar "leaf") (EVar "AsEntry"))) (EVar "grant")) (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "confineEnclosing") (EVar "shown")) (EVar "write")) (EVar "leaf")) (EVar "path")) (EVar "own")) (EFieldAccess (EVar "fileBounds") "value")))))
(DTypeSig false "confineEnclosing" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Leaf") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ElementForm")) (TyApp (TyCon "List") (TyCon "Held")))) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "confineEnclosing" ((PVar "shown") (PVar "write") (PVar "leaf") (PVar "path") (PVar "own") (PVar "modes")) (ELetGroup ((lgb "go" (clause ((PVar "refused") (PList)) (EVar "refused")) (clause ((PVar "refused") (PCons (PTuple (PVar "mode") (PVar "grant") (PVar "forms") PWild) (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "mode") (EVar "write")) (EApp (EVar "isEmptyL") (EVar "grant"))) (EApp (EApp (EVar "go") (EVar "refused")) (EVar "rest")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "confineForms") (EVar "shown")) (EBinOp "==" (EVar "leaf") (EVar "AsEntry"))) (EVar "grant")) (EVar "forms")) (EVar "path")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "refused")) (EVar "rest"))) (arm (PVar "said") () (EApp (EApp (EVar "go") (EVar "said")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "own")) (EVar "modes"))))
(DTypeSig true "refusal" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Confined")))
(DFunDef false "refusal" ((PCon "Some" (PVar "message"))) (EApp (EVar "RefusedWith") (EVar "message")))
(DFunDef false "refusal" ((PCon "None")) (EVar "Goes"))
(DTypeSig true "grantedEntry2" (TyFun (TyCon "Confine") (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None)))))
(DFunDef false "grantedEntry2" ((PVar "mode") (PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "path")) (EApp (EVar "VPrim") (ELam ((PVar "kind")) (EApp (EVar "VPrim") (ELam ((PVar "grant")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "mode")) (EVar "grant")) (EVar "path")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "path")) (EVar "kind")))))))))))
(DTypeSig true "grantedLink" (TyFun (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyFun (TyApp (TyCon "Value") (TyRow ("IO") None)) (TyEffect ("IO") None (TyApp (TyCon "Value") (TyRow ("IO") None))))) (TyApp (TyCon "Value") (TyRow ("IO") None))))
(DFunDef false "grantedLink" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "target")) (EApp (EVar "VPrim") (ELam ((PVar "path")) (EApp (EVar "VPrim") (ELam ((PVar "grant")) (EIf (EApp (EVar "holdsNul") (EVar "target")) (EApp (EVar "nulRefused") (EVar "Entry")) (EApp (EApp (EApp (EApp (EApp (EVar "confined") (EVar "True")) (EVar "Entry")) (EVar "grant")) (EVar "path")) (ELam (PWild) (EApp (EApp (EVar "f") (EVar "target")) (EVar "path"))))))))))))
