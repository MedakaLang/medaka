# META
source_lines=101
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/emitter_stamp.mdk — which sources the emitter that ran was
-- built from.
--
-- `medaka` compiles by running a second program, medaka_emitter, so an
-- answer about native code rests on two binaries. The emitter's stamp is baked
-- in when it is linked, and each emitter process writes its own to the file
-- `emitterStampEnv` names. The word is therefore that of the process that did
-- the compiling, whatever stands at its path before or after.
--
-- The stamp covers less than `medaka`'s own: the emitter's import closure,
-- `stdlib/` and `runtime/`. An edit elsewhere in `compiler/` does not rebuild the
-- emitter, and does not make it stale. `test/lib/emitter_fingerprint.sh`
-- computes it, for the build that bakes it and for the comparison here.
--
-- "Built from" is about source. The machine code of a fresh emitter is the
-- work of the emitter before it.
import driver.source_stamp.{BuildSources(..)}
import path as Path
import string.{trim}

emitterStampEnv : String
emitterStampEnv = "MEDAKA_EMITTER_STAMP"

-- # The emitter

-- Writes this process's stamp where the parent asked for it, if it did.
export
sayEmitterStamp : Unit -> <IO> Unit
sayEmitterStamp _ = match getEnv emitterStampEnv
  None | Some "" => ()
  Some path =>
    bestEffort
      "a parent that finds no stamp takes the emitter's sources for unknown"
      (writeFile path (buildFingerprint ()))

-- # The process that runs it

-- What each emitter run since `listenForEmitters` said, the latest first, ""
-- for one that said nothing. None while nobody listens.
heard : Ref (Option (List String))
heard = Ref None

-- Forgets what was heard and starts to listen.
export
listenForEmitters : Unit -> Unit
listenForEmitters _ = heard := Some []

-- What was heard since `listenForEmitters`; it stops the listening.
export
emittersHeard : Unit -> List String
emittersHeard _ =
  let said = optionOr [] !heard
  heard := None
  said

-- Runs an emitter by [run], which is given the assignment to put in its
-- environment, and notes what it says. The assignment is there, and empty, when
-- nobody listens, so an inherited one does not reach the emitter. [dir] is
-- private to the build. Each run gets a file of its own, so one that says
-- nothing is not credited with the word of the run before it.
export
hearingEmitter : String -> (String -> <IO> a) -> <IO> a
hearingEmitter dir run = match !heard
  None => run "\{emitterStampEnv}="
  Some said =>
    let path = Path.join dir "emitter-\{intToString (length said)}.stamp"
    let result = run "\{emitterStampEnv}=\{path}"
    heard := Some (resultOr "" (readFile path) :: said)
    result

-- How the stamps [said] compare with the sources now under [root]; None when no
-- emitter ran. The sources are hashed anew, since a record of an earlier hash
-- could outlive what it describes.
export
emitterSources : String -> List String -> <IO> Option BuildSources
emitterSources _ [] = None
emitterSources root said = match liveFingerprint root
  None => Some UnknownSources
  Some live => Some (compareStamps (Path.join root "compiler") live said)

-- The verdict on every run together: one stale emitter makes it stale, and one
-- that did not say makes it unknown.
compareStamps : String -> String -> List String -> BuildSources
compareStamps compilerDir live said
  | any (stamp => isDigest stamp && stamp /= live) said =
    StaleSources compilerDir
  | all (== live) said = MatchingSources
  | otherwise = UnknownSources

liveFingerprint : String -> <IO> Option String
liveFingerprint root =
  let script =
    "ROOT=$1; . \"$ROOT/test/lib/emitter_fingerprint.sh\" && src_fingerprint_full"
  match runCommand "sh" ["-c", script, "sh", root]
    Ok (0, out, _) if isDigest (trim out) => Some (trim out)
    _ => None

-- Whether [text] is as long as a SHA-256 digest. The checksum a machine without
-- one falls back to is too weak to prove a match.
isDigest : String -> Bool
isDigest text = stringLength text == 64
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("string") ((mem "trim" false))))
(DTypeSig false "emitterStampEnv" (TyCon "String"))
(DFunDef false "emitterStampEnv" () (ELit (LString "MEDAKA_EMITTER_STAMP")))
(DTypeSig true "sayEmitterStamp" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sayEmitterStamp" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "emitterStampEnv")) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a parent that finds no stamp takes the emitter's sources for unknown"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EVar "buildFingerprint") (ELit LUnit)))))))
(DTypeSig false "heard" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "heard" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "listenForEmitters" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "listenForEmitters" (PWild) (EApp (EApp (EVar "$setRef") (EVar "heard")) (EApp (EVar "Some") (EListLit))))
(DTypeSig true "emittersHeard" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emittersHeard" (PWild) (EBlock (DoLet false false (PVar "said") (EApp (EApp (EVar "optionOr") (EListLit)) (EUnOp "!" (EVar "heard")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "heard")) (EVar "None"))) (DoExpr (EVar "said"))))
(DTypeSig true "hearingEmitter" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "hearingEmitter" ((PVar "dir") (PVar "run")) (EMatch (EUnOp "!" (EVar "heard")) (arm (PCon "None") () (EApp (EVar "run") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitterStampEnv"))) (ELit (LString "="))))) (arm (PCon "Some" (PVar "said")) () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "Path.join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "emitter-")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "said"))))) (ELit (LString ".stamp"))))) (DoLet false false (PVar "result") (EApp (EVar "run") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitterStampEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "heard")) (EApp (EVar "Some") (EBinOp "::" (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path"))) (EVar "said"))))) (DoExpr (EVar "result"))))))
(DTypeSig true "emitterSources" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuildSources"))))))
(DFunDef false "emitterSources" (PWild (PList)) (EVar "None"))
(DFunDef false "emitterSources" ((PVar "root") (PVar "said")) (EMatch (EApp (EVar "liveFingerprint") (EVar "root")) (arm (PCon "None") () (EApp (EVar "Some") (EVar "UnknownSources"))) (arm (PCon "Some" (PVar "live")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "compareStamps") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "compiler")))) (EVar "live")) (EVar "said"))))))
(DTypeSig false "compareStamps" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "BuildSources")))))
(DFunDef false "compareStamps" ((PVar "compilerDir") (PVar "live") (PVar "said")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "stamp")) (EBinOp "&&" (EApp (EVar "isDigest") (EVar "stamp")) (EBinOp "/=" (EVar "stamp") (EVar "live"))))) (EVar "said")) (EApp (EVar "StaleSources") (EVar "compilerDir")) (EIf (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "live")))) (EVar "said")) (EVar "MatchingSources") (EIf (EVar "otherwise") (EVar "UnknownSources") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "liveFingerprint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "liveFingerprint" ((PVar "root")) (EBlock (DoLet false false (PVar "script") (ELit (LString "ROOT=$1; . \"$ROOT/test/lib/emitter_fingerprint.sh\" && src_fingerprint_full"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) ((GBool (EApp (EVar "isDigest") (EApp (EVar "trim") (EVar "out"))))) (EApp (EVar "Some") (EApp (EVar "trim") (EVar "out")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isDigest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDigest" ((PVar "text")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "text")) (ELit (LInt 64))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("string") ((mem "trim" false))))
(DTypeSig false "emitterStampEnv" (TyCon "String"))
(DFunDef false "emitterStampEnv" () (ELit (LString "MEDAKA_EMITTER_STAMP")))
(DTypeSig true "sayEmitterStamp" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sayEmitterStamp" (PWild) (EMatch (EApp (EVar "getEnv") (EVar "emitterStampEnv")) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "a parent that finds no stamp takes the emitter's sources for unknown"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EVar "buildFingerprint") (ELit LUnit)))))))
(DTypeSig false "heard" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "heard" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "listenForEmitters" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "listenForEmitters" (PWild) (EApp (EApp (EVar "$setRef") (EVar "heard")) (EApp (EVar "Some") (EListLit))))
(DTypeSig true "emittersHeard" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emittersHeard" (PWild) (EBlock (DoLet false false (PVar "said") (EApp (EApp (EVar "optionOr") (EListLit)) (EUnOp "!" (EVar "heard")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "heard")) (EVar "None"))) (DoExpr (EVar "said"))))
(DTypeSig true "hearingEmitter" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "hearingEmitter" ((PVar "dir") (PVar "run")) (EMatch (EUnOp "!" (EVar "heard")) (arm (PCon "None") () (EApp (EVar "run") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitterStampEnv"))) (ELit (LString "="))))) (arm (PCon "Some" (PVar "said")) () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "Path.join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "emitter-")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "said"))))) (ELit (LString ".stamp"))))) (DoLet false false (PVar "result") (EApp (EVar "run") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitterStampEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "heard")) (EApp (EVar "Some") (EBinOp "::" (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path"))) (EVar "said"))))) (DoExpr (EVar "result"))))))
(DTypeSig true "emitterSources" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuildSources"))))))
(DFunDef false "emitterSources" (PWild (PList)) (EVar "None"))
(DFunDef false "emitterSources" ((PVar "root") (PVar "said")) (EMatch (EApp (EVar "liveFingerprint") (EVar "root")) (arm (PCon "None") () (EApp (EVar "Some") (EVar "UnknownSources"))) (arm (PCon "Some" (PVar "live")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "compareStamps") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "compiler")))) (EVar "live")) (EVar "said"))))))
(DTypeSig false "compareStamps" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "BuildSources")))))
(DFunDef false "compareStamps" ((PVar "compilerDir") (PVar "live") (PVar "said")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "stamp")) (EBinOp "&&" (EApp (EVar "isDigest") (EVar "stamp")) (EBinOp "/=" (EVar "stamp") (EVar "live"))))) (EVar "said")) (EApp (EVar "StaleSources") (EVar "compilerDir")) (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "live")))) (EVar "said")) (EVar "MatchingSources") (EIf (EVar "otherwise") (EVar "UnknownSources") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "liveFingerprint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "liveFingerprint" ((PVar "root")) (EBlock (DoLet false false (PVar "script") (ELit (LString "ROOT=$1; . \"$ROOT/test/lib/emitter_fingerprint.sh\" && src_fingerprint_full"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) ((GBool (EApp (EVar "isDigest") (EApp (EVar "trim") (EVar "out"))))) (EApp (EVar "Some") (EApp (EVar "trim") (EVar "out")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isDigest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDigest" ((PVar "text")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "text")) (ELit (LInt 64))))
