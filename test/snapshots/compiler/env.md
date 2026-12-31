# META
source_lines=244
stages=DESUGAR,MARK
# SOURCE
-- Environments: reading a name, a lexical address or a method through the frames,
-- and adding frames and cells.

import eval.value.{Value(..), EvalEnv(..), EnvFrame(..)}
import frontend.ast.{Addr(..), Decl(..), ExternDecl(..)}
import hash_map as HM
import list.{lookup}
import support.opcount.{opBump}
import support.util.{contains, reverseL, startsWith}

export
indexedFrame : List (String, Ref v) -> EnvFrame v
indexedFrame cells = IndexedFrame cells (HM.fromList (reverseL cells))

export
frameCells : EnvFrame v -> List (String, Ref v)
frameCells (ScanFrame cells) = cells
frameCells (IndexedFrame cells _) = cells

-- The frames' cells, nearest first, for a consumer that reads names only.
export
envFrameCells : EvalEnv v -> List (List (String, Ref v))
envFrameCells (EvalEnv _ frames) = map frameCells frames

export
startsWithAt : String -> Bool
startsWithAt s = startsWith "@" s

-- The externs the program itself declares, which this engine cannot call.
-- `lookupFrames` reads it to say so of a name it does not find.  `medaka run` refuses
-- such a program first (`T-TARGET-NO-BINDING`); a driver without that check, such as
-- `check-policy`'s sample run, does not.
export
ffiExternNamesRef : Ref (List String)
ffiExternNamesRef = Ref []

export
externDeclNamesOfDecls : List Decl -> List String
externDeclNamesOfDecls [] = []
externDeclNamesOfDecls ((DExtern (ExternDecl { edName = n, ... })) :: rest) =
  n :: externDeclNamesOfDecls rest
externDeclNamesOfDecls ((DAttrib _ inner) :: rest) =
  externDeclNamesOfDecls [inner] ++ externDeclNamesOfDecls rest
externDeclNamesOfDecls (_ :: rest) = externDeclNamesOfDecls rest

export
lookupEnv : EvalEnv (Value e) -> String -> <e> Value e
lookupEnv (EvalEnv _ frames) name = lookupFrames frames name

-- Runtime externs have their own final frame. A module environment also carries
-- nearer local/import frames and a mutable global dispatcher frame, where a user
-- interface method may share an extern's spelling. Normal lexical lookup keeps
-- that method behavior; this lookup reaches the retained primitive cell instead.
export
lookupRuntimeBinding : EvalEnv (Value e) -> String -> <e> Value e
lookupRuntimeBinding (EvalEnv _ frames) name =
  lookupRuntimeBindingFrames frames name None

lookupRuntimeBindingFrames : List (EnvFrame (Value e)) ->
  String ->
  Option (Ref (Value e)) ->
  <e> Value e
lookupRuntimeBindingFrames [] name None =
  panic ("property runner: missing canonical runtime binding '" ++ name ++ "'")
lookupRuntimeBindingFrames [] name (Some cell) = readCell cell name
lookupRuntimeBindingFrames (frame :: rest) name found =
  match lookupFrameCell frame name
    Some cell => lookupRuntimeBindingFrames rest name (Some cell)
    None => lookupRuntimeBindingFrames rest name found

-- The non-panicking form.  `lookupEnv` on a missing name is a hard panic, which is
-- right for a program identifier (resolve already proved it bound) and wrong for a
-- synthetic cell whose absence is a normal answer (`withCallFile`'s file tag).
export
lookupEnvOpt : EvalEnv (Value e) -> String -> <e> Option (Value e)
lookupEnvOpt (EvalEnv _ frames) name = lookupFramesOpt frames name

lookupFramesOpt : List (EnvFrame (Value e)) -> String -> <e> Option (Value e)
lookupFramesOpt [] _ = None
-- Only a `ScanFrame` holds the file tag, the one name looked up here.
lookupFramesOpt ((IndexedFrame _ _) :: rest) name
  | name == evalFileTagName = lookupFramesOpt rest name
lookupFramesOpt (frame :: rest) name = match lookupFrameCell frame name
  Some cell => Some (readCell cell name)
  None => lookupFramesOpt rest name

export
foreignCallMessage : String -> String
foreignCallMessage name =
  "capability error: `\{name}` is a user-declared FFI extern and the interpreter cannot make a foreign C call; build a native binary with `medaka build`"

lookupFrames : List (EnvFrame (Value e)) -> String -> <e> Value e
lookupFrames [] name =
  if contains name !ffiExternNamesRef then
    panic (foreignCallMessage name)
  else
    panic ("unbound identifier: " ++ name)
lookupFrames (frame :: rest) name = match lookupFrameCell frame name
  Some cell => readCell cell name
  None => lookupFrames rest name

-- The dispatcher a method occurrence denotes, past any nearer binding of its name that
-- is no method.  A module may import a function that has a method's name (`Box`'s
-- `toList` beside `Foldable`'s), and the import's frame stands ahead of the global one.
-- With no dispatcher in any frame the answer is the nearest binding.
export
lookupMethod : EvalEnv (Value e) -> String -> <e> Value e
lookupMethod (EvalEnv _ frames) name = lookupMethodFrames frames frames name

lookupMethodFrames : List (EnvFrame (Value e)) ->
  List (EnvFrame (Value e)) ->
  String ->
  <e> Value e
lookupMethodFrames all frames0 name = go frames0
  where
    go [] = lookupFrames all name
    go (frame :: rest) = match lookupFrameCell frame name
      Some cell =>
        if isMethodBinding (readCell cell name) then
          readCell cell name
        else
          go rest
      None => go rest

-- A `VMulti` alone does not make a method: every top-level function is one, of its
-- clauses.  A dispatcher has a `VTypedImpl` among the candidates.
isMethodBinding : Value e -> Bool
isMethodBinding (VTypedImpl _ _ _ _ _) = True
isMethodBinding (VMulti vs) = anyTypedImpl vs
isMethodBinding _ = False

anyTypedImpl : List (Value e) -> Bool
anyTypedImpl [] = False
anyTypedImpl ((VTypedImpl _ _ _ _ _) :: _) = True
anyTypedImpl (_ :: rest) = anyTypedImpl rest

-- Read a top-level cell.  A value's cell is `VUninit` until its initialiser has
-- run, so a read before that is an internal error rather than a silent value.
export
readCell : Ref (Value e) -> String -> <e> Value e
readCell cell name = match !cell
  VUninit => uninitialisedRead name
  v => v

uninitialisedRead : String -> <e> Value e
uninitialisedRead name =
  panic
    "internal error: top-level value `\{name}` was read before it was initialised"

-- `opBump` counts the cells a scan passes, for test/diff_compiler_perf_scaling.sh.  A
-- probe of an indexed frame counts one.
export
lookupFrameCell : EnvFrame (Value e) -> String -> Option (Ref (Value e))
lookupFrameCell (ScanFrame cells) name = lookupCells cells name
lookupFrameCell (IndexedFrame _ index) name =
  opBump ()
  HM.get name index

lookupCells : List (String, Ref (Value e)) -> String -> Option (Ref (Value e))
lookupCells [] _ = None
lookupCells ((n, cell) :: rest) name =
  opBump ()
  if n == name then Some cell else lookupCells rest name

-- The cell a lexical address names, for `EVarAt`.  A global address is looked up by
-- name; a local one indexes the frame and the slot, and the name found there must be
-- the one expected, or the numbering of `annotate` and the evaluator's frames differ.
-- A call frame stays a list: arrays of slots were slower here
-- (archive/design/PERF-NOTES.md).
export
lookupAtAddr : EvalEnv (Value e) -> String -> Addr -> <e> Value e
lookupAtAddr env name AGlobal = lookupEnv env name
lookupAtAddr (EvalEnv _ frames) name (ALocal depth slot) =
  readCell
    (addrCell (frameCells (frameAtDepth frames depth name)) slot name)
    name

frameAtDepth : List (EnvFrame (Value e)) -> Int -> String -> EnvFrame (Value e)
frameAtDepth [] _ name = panic ("EVarAt: frame depth out of range for " ++ name)
frameAtDepth (frame :: rest) depth name
  | depth <= 0 = frame
  | otherwise = frameAtDepth rest (depth - 1) name

addrCell : List (String, Ref (Value e)) -> Int -> String -> Ref (Value e)
addrCell [] _ name = panic ("EVarAt: slot out of range for " ++ name)
addrCell ((n, cell) :: rest) slot name
  | slot > 0 = addrCell rest (slot - 1) name
  | n == name = cell
  | otherwise = panic "EVarAt: slot/name mismatch; want \{name}, found \{n}"

export
extendEnv : EvalEnv (Value e) -> List (String, Value e) -> EvalEnv (Value e)
extendEnv (EvalEnv facts frames) binds =
  EvalEnv facts (ScanFrame (map cellOf binds) :: frames)

cellOf : (String, Value e) -> (String, Ref (Value e))
cellOf (n, v) = (n, Ref v)

export
pushFrame : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  EvalEnv (Value e)
pushFrame (EvalEnv facts frames) frame =
  EvalEnv facts (ScanFrame frame :: frames)

export
findCell : List (String, Ref (Value e)) -> String -> Ref (Value e)
findCell [] name = panic ("findCell: missing " ++ name)
findCell ((n, cell) :: rest) name
  | n == name = cell
  | otherwise = findCell rest name

export
cellResult : (String, Ref (Value e)) -> (String, Value e)
cellResult (n, cell) = (n, !cell)

-- The name under which a module's environment holds the module's own file, which a
-- call reads to locate errors in its callee's body.  No identifier is spelled with `$`.
export
evalFileTagName : String
evalFileTagName = "$__evalFile__"

export
installFrameConsts : EnvFrame (Value e) -> List (String, Value e) -> <e> Unit
installFrameConsts frame consts =
  each
    ((n, v) => match lookupFrameCell frame n
      Some cell => cell := v
      None => panic ("findCell: missing " ++ n))
    consts

-- Keep one cell set for the installed primitives, apart from the global cells
-- that receive interface dispatchers. Duplicate extra extern rows preserve the
-- ordinary install order: the later row replaces the first matching cell.
export
runtimeCellsOf : List (String, Value e) -> <e> List (String, Ref (Value e))
runtimeCellsOf externs =
  let cells = map (fst >> (n => (n, Ref VUnit))) externs
  installFrameConsts (indexedFrame cells) externs
  cells

export
lookupBinding : String -> List (String, Value e) -> Option (Value e)
lookupBinding name bindings = lookup name bindings
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false) (mem "startsWith" false))))
(DTypeSig true "indexedFrame" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "EnvFrame") (TyVar "v"))))
(DFunDef false "indexedFrame" ((PVar "cells")) (EApp (EApp (EVar "IndexedFrame") (EVar "cells")) (EApp (EVar "HM.fromList") (EApp (EVar "reverseL") (EVar "cells")))))
(DTypeSig true "frameCells" (TyFun (TyApp (TyCon "EnvFrame") (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v"))))))
(DFunDef false "frameCells" ((PCon "ScanFrame" (PVar "cells"))) (EVar "cells"))
(DFunDef false "frameCells" ((PCon "IndexedFrame" (PVar "cells") PWild)) (EVar "cells"))
(DTypeSig true "envFrameCells" (TyFun (TyApp (TyCon "EvalEnv") (TyVar "v")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))))))
(DFunDef false "envFrameCells" ((PCon "EvalEnv" PWild (PVar "frames"))) (EApp (EApp (EVar "map") (EVar "frameCells")) (EVar "frames")))
(DTypeSig true "startsWithAt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithAt" ((PVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "s")))
(DTypeSig true "ffiExternNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ffiExternNamesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "externDeclNamesOfDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "externDeclNamesOfDecls" ((PList)) (EListLit))
(DFunDef false "externDeclNamesOfDecls" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "externDeclNamesOfDecls") (EVar "rest"))))
(DFunDef false "externDeclNamesOfDecls" ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "externDeclNamesOfDecls") (EListLit (EVar "inner"))) (EApp (EVar "externDeclNamesOfDecls") (EVar "rest"))))
(DFunDef false "externDeclNamesOfDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDeclNamesOfDecls") (EVar "rest")))
(DTypeSig true "lookupEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupEnv" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EVar "lookupFrames") (EVar "frames")) (EVar "name")))
(DTypeSig true "lookupRuntimeBinding" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupRuntimeBinding" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EApp (EVar "lookupRuntimeBindingFrames") (EVar "frames")) (EVar "name")) (EVar "None")))
(DTypeSig false "lookupRuntimeBindingFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupRuntimeBindingFrames" ((PList) (PVar "name") (PCon "None")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "property runner: missing canonical runtime binding '")) (EVar "name")) (ELit (LString "'")))))
(DFunDef false "lookupRuntimeBindingFrames" ((PList) (PVar "name") (PCon "Some" (PVar "cell"))) (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name")))
(DFunDef false "lookupRuntimeBindingFrames" ((PCons (PVar "frame") (PVar "rest")) (PVar "name") (PVar "found")) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EApp (EVar "lookupRuntimeBindingFrames") (EVar "rest")) (EVar "name")) (EApp (EVar "Some") (EVar "cell")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookupRuntimeBindingFrames") (EVar "rest")) (EVar "name")) (EVar "found")))))
(DTypeSig true "lookupEnvOpt" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupEnvOpt" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EVar "lookupFramesOpt") (EVar "frames")) (EVar "name")))
(DTypeSig false "lookupFramesOpt" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupFramesOpt" ((PList) PWild) (EVar "None"))
(DFunDef false "lookupFramesOpt" ((PCons (PCon "IndexedFrame" PWild PWild) (PVar "rest")) (PVar "name")) (EIf (EBinOp "==" (EVar "name") (EVar "evalFileTagName")) (EApp (EApp (EVar "lookupFramesOpt") (EVar "rest")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lookupFramesOpt" ((PCons (PVar "frame") (PVar "rest")) (PVar "name")) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EApp (EVar "Some") (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name")))) (arm (PCon "None") () (EApp (EApp (EVar "lookupFramesOpt") (EVar "rest")) (EVar "name")))))
(DTypeSig true "foreignCallMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "foreignCallMessage" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "capability error: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a user-declared FFI extern and the interpreter cannot make a foreign C call; build a native binary with `medaka build`"))))
(DTypeSig false "lookupFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupFrames" ((PList) (PVar "name")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EUnOp "!" (EVar "ffiExternNamesRef"))) (EApp (EVar "panic") (EApp (EVar "foreignCallMessage") (EVar "name"))) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "unbound identifier: ")) (EVar "name")))))
(DFunDef false "lookupFrames" ((PCons (PVar "frame") (PVar "rest")) (PVar "name")) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name"))) (arm (PCon "None") () (EApp (EApp (EVar "lookupFrames") (EVar "rest")) (EVar "name")))))
(DTypeSig true "lookupMethod" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupMethod" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EApp (EVar "lookupMethodFrames") (EVar "frames")) (EVar "frames")) (EVar "name")))
(DTypeSig false "lookupMethodFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupMethodFrames" ((PVar "all") (PVar "frames0") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "lookupFrames") (EVar "all")) (EVar "name"))) (clause ((PCons (PVar "frame") (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EIf (EApp (EVar "isMethodBinding") (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name"))) (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "frames0"))))
(DTypeSig false "isMethodBinding" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isMethodBinding" ((PCon "VTypedImpl" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isMethodBinding" ((PCon "VMulti" (PVar "vs"))) (EApp (EVar "anyTypedImpl") (EVar "vs")))
(DFunDef false "isMethodBinding" (PWild) (EVar "False"))
(DTypeSig false "anyTypedImpl" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Bool")))
(DFunDef false "anyTypedImpl" ((PList)) (EVar "False"))
(DFunDef false "anyTypedImpl" ((PCons (PCon "VTypedImpl" PWild PWild PWild PWild PWild) PWild)) (EVar "True"))
(DFunDef false "anyTypedImpl" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyTypedImpl") (EVar "rest")))
(DTypeSig true "readCell" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "readCell" ((PVar "cell") (PVar "name")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "VUninit") () (EApp (EVar "uninitialisedRead") (EVar "name"))) (arm (PVar "v") () (EVar "v"))))
(DTypeSig false "uninitialisedRead" (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "uninitialisedRead" ((PVar "name")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: top-level value `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` was read before it was initialised")))))
(DTypeSig true "lookupFrameCell" (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupFrameCell" ((PCon "ScanFrame" (PVar "cells")) (PVar "name")) (EApp (EApp (EVar "lookupCells") (EVar "cells")) (EVar "name")))
(DFunDef false "lookupFrameCell" ((PCon "IndexedFrame" PWild (PVar "index")) (PVar "name")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "HM.get") (EVar "name")) (EVar "index")))))
(DTypeSig false "lookupCells" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupCells" ((PList) PWild) (EVar "None"))
(DFunDef false "lookupCells" ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest")) (PVar "name")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "cell")) (EApp (EApp (EVar "lookupCells") (EVar "rest")) (EVar "name"))))))
(DTypeSig true "lookupAtAddr" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupAtAddr" ((PVar "env") (PVar "name") (PCon "AGlobal")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name")))
(DFunDef false "lookupAtAddr" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name") (PCon "ALocal" (PVar "depth") (PVar "slot"))) (EApp (EApp (EVar "readCell") (EApp (EApp (EApp (EVar "addrCell") (EApp (EVar "frameCells") (EApp (EApp (EApp (EVar "frameAtDepth") (EVar "frames")) (EVar "depth")) (EVar "name")))) (EVar "slot")) (EVar "name"))) (EVar "name")))
(DTypeSig false "frameAtDepth" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "frameAtDepth" ((PList) PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "EVarAt: frame depth out of range for ")) (EVar "name"))))
(DFunDef false "frameAtDepth" ((PCons (PVar "frame") (PVar "rest")) (PVar "depth") (PVar "name")) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "frame") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "frameAtDepth") (EVar "rest")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addrCell" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "addrCell" ((PList) PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "EVarAt: slot out of range for ")) (EVar "name"))))
(DFunDef false "addrCell" ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest")) (PVar "slot") (PVar "name")) (EIf (EBinOp ">" (EVar "slot") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "addrCell") (EVar "rest")) (EBinOp "-" (EVar "slot") (ELit (LInt 1)))) (EVar "name")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EVar "cell") (EIf (EVar "otherwise") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EVarAt: slot/name mismatch; want ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", found "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "extendEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "extendEnv" ((PCon "EvalEnv" (PVar "facts") (PVar "frames")) (PVar "binds")) (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "::" (EApp (EVar "ScanFrame") (EApp (EApp (EVar "map") (EVar "cellOf")) (EVar "binds"))) (EVar "frames"))))
(DTypeSig false "cellOf" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cellOf" ((PTuple (PVar "n") (PVar "v"))) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "v"))))
(DTypeSig true "pushFrame" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pushFrame" ((PCon "EvalEnv" (PVar "facts") (PVar "frames")) (PVar "frame")) (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "::" (EApp (EVar "ScanFrame") (EVar "frame")) (EVar "frames"))))
(DTypeSig true "findCell" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "findCell" ((PList) (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "findCell: missing ")) (EVar "name"))))
(DFunDef false "findCell" ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest")) (PVar "name")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EVar "cell") (EIf (EVar "otherwise") (EApp (EApp (EVar "findCell") (EVar "rest")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "cellResult" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))) (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cellResult" ((PTuple (PVar "n") (PVar "cell"))) (ETuple (EVar "n") (EUnOp "!" (EVar "cell"))))
(DTypeSig true "evalFileTagName" (TyCon "String"))
(DFunDef false "evalFileTagName" () (ELit (LString "$__evalFile__")))
(DTypeSig true "installFrameConsts" (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "installFrameConsts" ((PVar "frame") (PVar "consts")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "n") (PVar "v"))) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "n")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "findCell: missing ")) (EVar "n"))))))) (EVar "consts")))
(DTypeSig true "runtimeCellsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "runtimeCellsOf" ((PVar "externs")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit")))))) (EVar "externs"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EApp (EVar "indexedFrame") (EVar "cells"))) (EVar "externs"))) (DoExpr (EVar "cells"))))
(DTypeSig true "lookupBinding" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupBinding" ((PVar "name") (PVar "bindings")) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "bindings")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false) (mem "startsWith" false))))
(DTypeSig true "indexedFrame" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "EnvFrame") (TyVar "v"))))
(DFunDef false "indexedFrame" ((PVar "cells")) (EApp (EApp (EVar "IndexedFrame") (EVar "cells")) (EApp (EVar "HM.fromList") (EApp (EVar "reverseL") (EVar "cells")))))
(DTypeSig true "frameCells" (TyFun (TyApp (TyCon "EnvFrame") (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v"))))))
(DFunDef false "frameCells" ((PCon "ScanFrame" (PVar "cells"))) (EVar "cells"))
(DFunDef false "frameCells" ((PCon "IndexedFrame" (PVar "cells") PWild)) (EVar "cells"))
(DTypeSig true "envFrameCells" (TyFun (TyApp (TyCon "EvalEnv") (TyVar "v")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))))))
(DFunDef false "envFrameCells" ((PCon "EvalEnv" PWild (PVar "frames"))) (EApp (EApp (EMethodRef "map") (EVar "frameCells")) (EVar "frames")))
(DTypeSig true "startsWithAt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithAt" ((PVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "s")))
(DTypeSig true "ffiExternNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ffiExternNamesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "externDeclNamesOfDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "externDeclNamesOfDecls" ((PList)) (EListLit))
(DFunDef false "externDeclNamesOfDecls" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "externDeclNamesOfDecls") (EVar "rest"))))
(DFunDef false "externDeclNamesOfDecls" ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "externDeclNamesOfDecls") (EListLit (EVar "inner"))) (EApp (EVar "externDeclNamesOfDecls") (EVar "rest"))))
(DFunDef false "externDeclNamesOfDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDeclNamesOfDecls") (EVar "rest")))
(DTypeSig true "lookupEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupEnv" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EVar "lookupFrames") (EVar "frames")) (EVar "name")))
(DTypeSig true "lookupRuntimeBinding" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupRuntimeBinding" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EApp (EVar "lookupRuntimeBindingFrames") (EVar "frames")) (EVar "name")) (EVar "None")))
(DTypeSig false "lookupRuntimeBindingFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupRuntimeBindingFrames" ((PList) (PVar "name") (PCon "None")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "property runner: missing canonical runtime binding '")) (EVar "name")) (ELit (LString "'")))))
(DFunDef false "lookupRuntimeBindingFrames" ((PList) (PVar "name") (PCon "Some" (PVar "cell"))) (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name")))
(DFunDef false "lookupRuntimeBindingFrames" ((PCons (PVar "frame") (PVar "rest")) (PVar "name") (PVar "found")) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EApp (EVar "lookupRuntimeBindingFrames") (EVar "rest")) (EVar "name")) (EApp (EVar "Some") (EVar "cell")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookupRuntimeBindingFrames") (EVar "rest")) (EVar "name")) (EVar "found")))))
(DTypeSig true "lookupEnvOpt" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupEnvOpt" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EVar "lookupFramesOpt") (EVar "frames")) (EVar "name")))
(DTypeSig false "lookupFramesOpt" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupFramesOpt" ((PList) PWild) (EVar "None"))
(DFunDef false "lookupFramesOpt" ((PCons (PCon "IndexedFrame" PWild PWild) (PVar "rest")) (PVar "name")) (EIf (EBinOp "==" (EVar "name") (EVar "evalFileTagName")) (EApp (EApp (EVar "lookupFramesOpt") (EVar "rest")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lookupFramesOpt" ((PCons (PVar "frame") (PVar "rest")) (PVar "name")) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EApp (EVar "Some") (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name")))) (arm (PCon "None") () (EApp (EApp (EVar "lookupFramesOpt") (EVar "rest")) (EVar "name")))))
(DTypeSig true "foreignCallMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "foreignCallMessage" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "capability error: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a user-declared FFI extern and the interpreter cannot make a foreign C call; build a native binary with `medaka build`"))))
(DTypeSig false "lookupFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupFrames" ((PList) (PVar "name")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EUnOp "!" (EVar "ffiExternNamesRef"))) (EApp (EVar "panic") (EApp (EVar "foreignCallMessage") (EVar "name"))) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "unbound identifier: ")) (EVar "name")))))
(DFunDef false "lookupFrames" ((PCons (PVar "frame") (PVar "rest")) (PVar "name")) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name"))) (arm (PCon "None") () (EApp (EApp (EVar "lookupFrames") (EVar "rest")) (EVar "name")))))
(DTypeSig true "lookupMethod" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupMethod" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name")) (EApp (EApp (EApp (EVar "lookupMethodFrames") (EVar "frames")) (EVar "frames")) (EVar "name")))
(DTypeSig false "lookupMethodFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupMethodFrames" ((PVar "all") (PVar "frames0") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "lookupFrames") (EDictApp "all")) (EVar "name"))) (clause ((PCons (PVar "frame") (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "name")) (arm (PCon "Some" (PVar "cell")) () (EIf (EApp (EVar "isMethodBinding") (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name"))) (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "name")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "frames0"))))
(DTypeSig false "isMethodBinding" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isMethodBinding" ((PCon "VTypedImpl" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isMethodBinding" ((PCon "VMulti" (PVar "vs"))) (EApp (EVar "anyTypedImpl") (EVar "vs")))
(DFunDef false "isMethodBinding" (PWild) (EVar "False"))
(DTypeSig false "anyTypedImpl" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Bool")))
(DFunDef false "anyTypedImpl" ((PList)) (EVar "False"))
(DFunDef false "anyTypedImpl" ((PCons (PCon "VTypedImpl" PWild PWild PWild PWild PWild) PWild)) (EVar "True"))
(DFunDef false "anyTypedImpl" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyTypedImpl") (EVar "rest")))
(DTypeSig true "readCell" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "readCell" ((PVar "cell") (PVar "name")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "VUninit") () (EApp (EVar "uninitialisedRead") (EVar "name"))) (arm (PVar "v") () (EVar "v"))))
(DTypeSig false "uninitialisedRead" (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "uninitialisedRead" ((PVar "name")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: top-level value `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` was read before it was initialised")))))
(DTypeSig true "lookupFrameCell" (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupFrameCell" ((PCon "ScanFrame" (PVar "cells")) (PVar "name")) (EApp (EApp (EVar "lookupCells") (EVar "cells")) (EVar "name")))
(DFunDef false "lookupFrameCell" ((PCon "IndexedFrame" PWild (PVar "index")) (PVar "name")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "HM.get") (EVar "name")) (EMethodRef "index")))))
(DTypeSig false "lookupCells" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupCells" ((PList) PWild) (EVar "None"))
(DFunDef false "lookupCells" ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest")) (PVar "name")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "cell")) (EApp (EApp (EVar "lookupCells") (EVar "rest")) (EVar "name"))))))
(DTypeSig true "lookupAtAddr" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "lookupAtAddr" ((PVar "env") (PVar "name") (PCon "AGlobal")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name")))
(DFunDef false "lookupAtAddr" ((PCon "EvalEnv" PWild (PVar "frames")) (PVar "name") (PCon "ALocal" (PVar "depth") (PVar "slot"))) (EApp (EApp (EVar "readCell") (EApp (EApp (EApp (EVar "addrCell") (EApp (EVar "frameCells") (EApp (EApp (EApp (EVar "frameAtDepth") (EVar "frames")) (EVar "depth")) (EVar "name")))) (EVar "slot")) (EVar "name"))) (EVar "name")))
(DTypeSig false "frameAtDepth" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "frameAtDepth" ((PList) PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "EVarAt: frame depth out of range for ")) (EVar "name"))))
(DFunDef false "frameAtDepth" ((PCons (PVar "frame") (PVar "rest")) (PVar "depth") (PVar "name")) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "frame") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "frameAtDepth") (EVar "rest")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addrCell" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "addrCell" ((PList) PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "EVarAt: slot out of range for ")) (EVar "name"))))
(DFunDef false "addrCell" ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest")) (PVar "slot") (PVar "name")) (EIf (EBinOp ">" (EVar "slot") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "addrCell") (EVar "rest")) (EBinOp "-" (EVar "slot") (ELit (LInt 1)))) (EVar "name")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EVar "cell") (EIf (EVar "otherwise") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EVarAt: slot/name mismatch; want ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", found "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "extendEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "extendEnv" ((PCon "EvalEnv" (PVar "facts") (PVar "frames")) (PVar "binds")) (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "::" (EApp (EVar "ScanFrame") (EApp (EApp (EMethodRef "map") (EVar "cellOf")) (EVar "binds"))) (EVar "frames"))))
(DTypeSig false "cellOf" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "cellOf" ((PTuple (PVar "n") (PVar "v"))) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "v"))))
(DTypeSig true "pushFrame" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pushFrame" ((PCon "EvalEnv" (PVar "facts") (PVar "frames")) (PVar "frame")) (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EBinOp "::" (EApp (EVar "ScanFrame") (EVar "frame")) (EVar "frames"))))
(DTypeSig true "findCell" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "findCell" ((PList) (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "findCell: missing ")) (EVar "name"))))
(DFunDef false "findCell" ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest")) (PVar "name")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EVar "cell") (EIf (EVar "otherwise") (EApp (EApp (EVar "findCell") (EVar "rest")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "cellResult" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))) (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "cellResult" ((PTuple (PVar "n") (PVar "cell"))) (ETuple (EVar "n") (EUnOp "!" (EVar "cell"))))
(DTypeSig true "evalFileTagName" (TyCon "String"))
(DFunDef false "evalFileTagName" () (ELit (LString "$__evalFile__")))
(DTypeSig true "installFrameConsts" (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "installFrameConsts" ((PVar "frame") (PVar "consts")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "n") (PVar "v"))) (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "n")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "findCell: missing ")) (EVar "n"))))))) (EVar "consts")))
(DTypeSig true "runtimeCellsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "runtimeCellsOf" ((PVar "externs")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EVar "VUnit")))))) (EVar "externs"))) (DoExpr (EApp (EApp (EVar "installFrameConsts") (EApp (EVar "indexedFrame") (EVar "cells"))) (EVar "externs"))) (DoExpr (EVar "cells"))))
(DTypeSig true "lookupBinding" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "lookupBinding" ((PVar "name") (PVar "bindings")) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "bindings")))
