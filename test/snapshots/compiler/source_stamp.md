# META
source_lines=144
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/source_stamp.mdk — the staleness guard's stat cache.
--
-- The guard compares the fingerprint baked into the binary with one computed
-- over every compiler and stdlib source, on every invocation. Hashing the
-- contents is a shell pipeline; this module lets an unchanged tree skip it.
-- It records the content fingerprint in `<root>/.medaka/source-stamp` beside a
-- signature of each source's path, size and modification time, and reuses the
-- fingerprint while a fresh walk yields the same signature.
--
-- A modification time has one-second resolution, so a record is trusted only
-- when it was taken in a later second than every time it holds: an edit after
-- such a walk moves the file's time to at least the walk's second, which
-- changes the signature. A record that fails the rule is ignored, and a walk
-- that fails it is not recorded.
import path as Path
import list.{sort}
import string.{endsWith, join, split}
import support.content_digest.{sha256Hex}

-- How the fingerprint baked into a binary compares with the sources it serves.
-- An absent stamp or source tree leaves the identity unknown; `StaleSources`
-- carries the compiler directory that differs.
public export data BuildSources =
  | UnknownSources
  | MatchingSources
  | StaleSources String
  deriving (Eq, Debug)

-- The rows a walk has gathered, one per source, and the newest modification
-- time among them.
data Rows = Rows { gathered : List String, newest : Float }

-- A directory nested deeper than this ends the walk. Neither tree is this
-- deep; the bound stops a symbolic-link loop.
export
maxDepth : Int
maxDepth = 16

-- The sources the fingerprint covers: `find -name '*.mdk' -not -name
-- '*_test.mdk'`.
export
isSource : String -> Bool
isSource name = endsWith ".mdk" name && not (endsWith "_test.mdk" name)

-- The rows of every source below [dir], added to [acc]. None when a directory
-- cannot be read or the tree is deeper than `maxDepth`. A project's `.medaka`
-- is passed over: it holds the toolchain's caches, one file per linted source,
-- and no source.
dirRows : Int -> String -> Rows -> <IO> Option Rows
dirRows depth dir acc =
  if depth > maxDepth then
    None
  else match listDir dir
    Err _ => None
    Ok names => entryRows depth dir names acc

entryRows : Int -> String -> List String -> Rows -> <IO> Option Rows
entryRows depth dir names acc0 = go names acc0
  where
    go [] acc = Some acc
    go (".medaka" :: rest) acc = go rest acc
    go (name :: rest) acc =
      let full = Path.join dir name
      match statFile full
        -- An entry that cannot be examined still changes the signature when
        -- it starts or stops being one.
        Err _ =>
          go rest (if isSource name then withRow "\{full} ?" 0.0 acc else acc)
        Ok (size, isDirectory, _, mtime) =>
          if isDirectory then match dirRows (depth + 1) full acc
            None => None
            Some inner => go rest inner
          else if isSource name then
            go
              rest
              (withRow
                "\{full} \{intToString size} \{intToString (floatToInt mtime)}"
                mtime
                acc)
          else
            go rest acc

withRow : String -> Float -> Rows -> Rows
withRow row mtime acc = Rows {
  gathered = row :: acc.gathered,
  newest = max mtime acc.newest,
}

-- The signature of the sources under [root], and whether a record taken by
-- this walk may be trusted: [startedAt] is in a later second than every
-- modification time seen.
data Walk = Walk { signature : String, settled : Bool }

walkSources : String -> Float -> <IO> Option Walk
walkSources root startedAt = do
  compilerRows <- dirRows 0 (Path.join root "compiler") (Rows [] 0.0)
  rows <- dirRows 0 (Path.join root "stdlib") compilerRows
  Some Walk {
    signature = sha256Hex (join "\n" (sort rows.gathered)),
    settled = floatToInt startedAt > floatToInt rows.newest,
  }

stampPath : String -> String
stampPath root = Path.join (Path.join root ".medaka") "source-stamp"

-- The fingerprint recorded under [root] for [signature]. Only a settled walk
-- records, and a file edited since then no longer has the time its row holds.
recorded : String -> String -> <IO> Option String
recorded root signature = match readFile (stampPath root)
  Err _ => None
  Ok text => match split " " text
    ["v1", sig, fingerprint, "\n"] if sig == signature
      && stringLength fingerprint > 0 => Some fingerprint
    _ => None

-- The fingerprint of the sources under [root]: the recorded one while the
-- tree's signature is the recorded signature, else what [hashContents]
-- computes, which a settled walk records. A tree that cannot be walked or a
-- record that cannot be written leaves every invocation hashing, as before.
export
sourceFingerprint : String ->
  (String -> <IO> Option String) ->
  <IO> Option String
sourceFingerprint root hashContents =
  sourceFingerprintAt (wallTimeSec ()) root hashContents

-- `sourceFingerprint` for a walk that starts at [startedAt], in seconds since
-- the epoch.
sourceFingerprintAt : Float ->
  String ->
  (String -> <IO> Option String) ->
  <IO> Option String
sourceFingerprintAt startedAt root hashContents =
  match walkSources root startedAt
    None => hashContents root
    Some walk => match recorded root walk.signature
      Some fingerprint => Some fingerprint
      None =>
        let live = hashContents root
        let _ = match live
          Some fingerprint if walk.settled =>
            writeFile (stampPath root) "v1 \{walk.signature} \{fingerprint} \n"
          _ => Ok ()
        live
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DData Public "BuildSources" () ((variant "UnknownSources" (ConPos)) (variant "MatchingSources" (ConPos)) (variant "StaleSources" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "BuildSources")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "UnknownSources") (PCon "UnknownSources")) () (EVar "True")) (arm (PTuple (PCon "MatchingSources") (PCon "MatchingSources")) () (EVar "True")) (arm (PTuple (PCon "StaleSources" (PVar "$der$a0")) (PCon "StaleSources" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "BuildSources")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UnknownSources") () (ELit (LString "UnknownSources"))) (arm (PCon "MatchingSources") () (ELit (LString "MatchingSources"))) (arm (PCon "StaleSources" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StaleSources ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "Rows" () ((variant "Rows" (ConNamed (field "gathered" (TyApp (TyCon "List") (TyCon "String"))) (field "newest" (TyCon "Float"))))) ())
(DTypeSig true "maxDepth" (TyCon "Int"))
(DFunDef false "maxDepth" () (ELit (LInt 16)))
(DTypeSig true "isSource" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSource" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "name")))))
(DTypeSig false "dirRows" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Rows") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Rows")))))))
(DFunDef false "dirRows" ((PVar "depth") (PVar "dir") (PVar "acc")) (EIf (EBinOp ">" (EVar "depth") (EVar "maxDepth")) (EVar "None") (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EApp (EVar "entryRows") (EVar "depth")) (EVar "dir")) (EVar "names")) (EVar "acc"))))))
(DTypeSig false "entryRows" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Rows") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Rows"))))))))
(DFunDef false "entryRows" ((PVar "depth") (PVar "dir") (PVar "names") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Some") (EVar "acc"))) (clause ((PCons (PLit (LString ".medaka")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "Path.join") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "statFile") (EVar "full")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EVar "isSource") (EVar "name")) (EApp (EApp (EApp (EVar "withRow") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " ?")))) (ELit (LFloat 0.0))) (EVar "acc")) (EVar "acc")))) (arm (PCon "Ok" (PTuple (PVar "size") (PVar "isDirectory") PWild (PVar "mtime"))) () (EIf (EVar "isDirectory") (EMatch (EApp (EApp (EApp (EVar "dirRows") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "full")) (EVar "acc")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "inner")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "inner")))) (EIf (EApp (EVar "isSource") (EVar "name")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "withRow") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "floatToInt") (EVar "mtime"))))) (ELit (LString "")))) (EVar "mtime")) (EVar "acc"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))))))))))) (EApp (EApp (EVar "go") (EVar "names")) (EVar "acc0"))))
(DTypeSig false "withRow" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "Rows") (TyCon "Rows")))))
(DFunDef false "withRow" ((PVar "row") (PVar "mtime") (PVar "acc")) (ERecordCreate "Rows" ((fa "gathered" (EBinOp "::" (EVar "row") (EFieldAccess (EVar "acc") "gathered"))) (fa "newest" (EApp (EApp (EVar "max") (EVar "mtime")) (EFieldAccess (EVar "acc") "newest"))))))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "signature" (TyCon "String")) (field "settled" (TyCon "Bool"))))) ())
(DTypeSig false "walkSources" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Walk"))))))
(DFunDef false "walkSources" ((PVar "root") (PVar "startedAt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "dirRows") (ELit (LInt 0))) (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "compiler")))) (EApp (EApp (EVar "Rows") (EListLit)) (ELit (LFloat 0.0))))) (ELam ((PVar "compilerRows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "dirRows") (ELit (LInt 0))) (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "stdlib")))) (EVar "compilerRows"))) (ELam ((PVar "rows")) (EApp (EVar "Some") (ERecordCreate "Walk" ((fa "signature" (EApp (EVar "sha256Hex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EVar "sort") (EFieldAccess (EVar "rows") "gathered"))))) (fa "settled" (EBinOp ">" (EApp (EVar "floatToInt") (EVar "startedAt")) (EApp (EVar "floatToInt") (EFieldAccess (EVar "rows") "newest"))))))))))))
(DTypeSig false "stampPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampPath" ((PVar "root")) (EApp (EApp (EVar "Path.join") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "source-stamp"))))
(DTypeSig false "recorded" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recorded" ((PVar "root") (PVar "signature")) (EMatch (EApp (EVar "readFile") (EApp (EVar "stampPath") (EVar "root"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "text")) (arm (PList (PLit (LString "v1")) (PVar "sig") (PVar "fingerprint") (PLit (LString "\n"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "sig") (EVar "signature")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "fingerprint")) (ELit (LInt 0)))))) (EApp (EVar "Some") (EVar "fingerprint"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "sourceFingerprint" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "sourceFingerprint" ((PVar "root") (PVar "hashContents")) (EApp (EApp (EApp (EVar "sourceFingerprintAt") (EApp (EVar "wallTimeSec") (ELit LUnit))) (EVar "root")) (EVar "hashContents")))
(DTypeSig false "sourceFingerprintAt" (TyFun (TyCon "Float") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "sourceFingerprintAt" ((PVar "startedAt") (PVar "root") (PVar "hashContents")) (EMatch (EApp (EApp (EVar "walkSources") (EVar "root")) (EVar "startedAt")) (arm (PCon "None") () (EApp (EVar "hashContents") (EVar "root"))) (arm (PCon "Some" (PVar "walk")) () (EMatch (EApp (EApp (EVar "recorded") (EVar "root")) (EFieldAccess (EVar "walk") "signature")) (arm (PCon "Some" (PVar "fingerprint")) () (EApp (EVar "Some") (EVar "fingerprint"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "live") (EApp (EVar "hashContents") (EVar "root"))) (DoLet false false PWild (EMatch (EVar "live") (arm (PCon "Some" (PVar "fingerprint")) ((GBool (EFieldAccess (EVar "walk") "settled"))) (EApp (EApp (EVar "writeFile") (EApp (EVar "stampPath") (EVar "root"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "v1 ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "walk") "signature"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString " \n"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))) (DoExpr (EVar "live"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DData Public "BuildSources" () ((variant "UnknownSources" (ConPos)) (variant "MatchingSources" (ConPos)) (variant "StaleSources" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "BuildSources")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "UnknownSources") (PCon "UnknownSources")) () (EVar "True")) (arm (PTuple (PCon "MatchingSources") (PCon "MatchingSources")) () (EVar "True")) (arm (PTuple (PCon "StaleSources" (PVar "$der$a0")) (PCon "StaleSources" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "BuildSources")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UnknownSources") () (ELit (LString "UnknownSources"))) (arm (PCon "MatchingSources") () (ELit (LString "MatchingSources"))) (arm (PCon "StaleSources" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StaleSources ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Private "Rows" () ((variant "Rows" (ConNamed (field "gathered" (TyApp (TyCon "List") (TyCon "String"))) (field "newest" (TyCon "Float"))))) ())
(DTypeSig true "maxDepth" (TyCon "Int"))
(DFunDef false "maxDepth" () (ELit (LInt 16)))
(DTypeSig true "isSource" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSource" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "name")))))
(DTypeSig false "dirRows" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Rows") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Rows")))))))
(DFunDef false "dirRows" ((PVar "depth") (PVar "dir") (PVar "acc")) (EIf (EBinOp ">" (EVar "depth") (EVar "maxDepth")) (EVar "None") (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EApp (EVar "entryRows") (EVar "depth")) (EVar "dir")) (EVar "names")) (EVar "acc"))))))
(DTypeSig false "entryRows" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Rows") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Rows"))))))))
(DFunDef false "entryRows" ((PVar "depth") (PVar "dir") (PVar "names") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Some") (EVar "acc"))) (clause ((PCons (PLit (LString ".medaka")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "Path.join") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "statFile") (EVar "full")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EVar "isSource") (EVar "name")) (EApp (EApp (EApp (EVar "withRow") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " ?")))) (ELit (LFloat 0.0))) (EVar "acc")) (EVar "acc")))) (arm (PCon "Ok" (PTuple (PVar "size") (PVar "isDirectory") PWild (PVar "mtime"))) () (EIf (EVar "isDirectory") (EMatch (EApp (EApp (EApp (EVar "dirRows") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "full")) (EVar "acc")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "inner")) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "inner")))) (EIf (EApp (EVar "isSource") (EVar "name")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "withRow") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "floatToInt") (EVar "mtime"))))) (ELit (LString "")))) (EVar "mtime")) (EVar "acc"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))))))))))) (EApp (EApp (EVar "go") (EVar "names")) (EVar "acc0"))))
(DTypeSig false "withRow" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyCon "Rows") (TyCon "Rows")))))
(DFunDef false "withRow" ((PVar "row") (PVar "mtime") (PVar "acc")) (ERecordCreate "Rows" ((fa "gathered" (EBinOp "::" (EVar "row") (EFieldAccess (EVar "acc") "gathered"))) (fa "newest" (EApp (EApp (EMethodRef "max") (EVar "mtime")) (EFieldAccess (EVar "acc") "newest"))))))
(DData Private "Walk" () ((variant "Walk" (ConNamed (field "signature" (TyCon "String")) (field "settled" (TyCon "Bool"))))) ())
(DTypeSig false "walkSources" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Walk"))))))
(DFunDef false "walkSources" ((PVar "root") (PVar "startedAt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "dirRows") (ELit (LInt 0))) (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "compiler")))) (EApp (EApp (EVar "Rows") (EListLit)) (ELit (LFloat 0.0))))) (ELam ((PVar "compilerRows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "dirRows") (ELit (LInt 0))) (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString "stdlib")))) (EVar "compilerRows"))) (ELam ((PVar "rows")) (EApp (EVar "Some") (ERecordCreate "Walk" ((fa "signature" (EApp (EVar "sha256Hex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EVar "sort") (EFieldAccess (EVar "rows") "gathered"))))) (fa "settled" (EBinOp ">" (EApp (EVar "floatToInt") (EVar "startedAt")) (EApp (EVar "floatToInt") (EFieldAccess (EVar "rows") "newest"))))))))))))
(DTypeSig false "stampPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampPath" ((PVar "root")) (EApp (EApp (EVar "Path.join") (EApp (EApp (EVar "Path.join") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "source-stamp"))))
(DTypeSig false "recorded" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recorded" ((PVar "root") (PVar "signature")) (EMatch (EApp (EVar "readFile") (EApp (EVar "stampPath") (EVar "root"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "text")) (arm (PList (PLit (LString "v1")) (PVar "sig") (PVar "fingerprint") (PLit (LString "\n"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "sig") (EVar "signature")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "fingerprint")) (ELit (LInt 0)))))) (EApp (EVar "Some") (EVar "fingerprint"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "sourceFingerprint" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "sourceFingerprint" ((PVar "root") (PVar "hashContents")) (EApp (EApp (EApp (EVar "sourceFingerprintAt") (EApp (EVar "wallTimeSec") (ELit LUnit))) (EVar "root")) (EVar "hashContents")))
(DTypeSig false "sourceFingerprintAt" (TyFun (TyCon "Float") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "sourceFingerprintAt" ((PVar "startedAt") (PVar "root") (PVar "hashContents")) (EMatch (EApp (EApp (EVar "walkSources") (EVar "root")) (EVar "startedAt")) (arm (PCon "None") () (EApp (EVar "hashContents") (EVar "root"))) (arm (PCon "Some" (PVar "walk")) () (EMatch (EApp (EApp (EVar "recorded") (EVar "root")) (EFieldAccess (EVar "walk") "signature")) (arm (PCon "Some" (PVar "fingerprint")) () (EApp (EVar "Some") (EVar "fingerprint"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "live") (EApp (EVar "hashContents") (EVar "root"))) (DoLet false false PWild (EMatch (EVar "live") (arm (PCon "Some" (PVar "fingerprint")) ((GBool (EFieldAccess (EVar "walk") "settled"))) (EApp (EApp (EVar "writeFile") (EApp (EVar "stampPath") (EVar "root"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "v1 ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "walk") "signature"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString " \n"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))) (DoExpr (EVar "live"))))))))
