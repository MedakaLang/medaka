# META
source_lines=245
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_record.mdk — what a name written in one module resolves to, and the
-- record of its declarations and uses.

import frontend.ast.{Loc(..)}
import hash_map.{HashMap}
import list.{drop, findMap, reverse, unique}
import support.util.{splitOnChar, splitLast}
import tools.refindex_context.{Ctx, bump, hmGetC, hmSetC, nextFresh, originFor}
import tools.refindex_data.{LooseUse(..)}
import tools.refindex_keys.{
  sep, nsIface, inertKey, scopeSlot, extKey, keyModId, ifaceTyKey
}
import tools.refindex_sites.{withUri, lastSegment, startLineOf}

-- The module a walk is in: the build's state, the module's id and file, and its scope.
--   names   : scope slot -> the key of its own or imported name
--   aliases : qualifier -> the modules it names, from `import S as A` or derived from
--             any other import
--   clashes : scope slot -> the further keys two imports of one rung bind it to
public export data Walk = Walk {
  ctx : Ctx,
  me : String,
  uri : String,
  names : HashMap String String,
  aliases : HashMap String (List String),
  clashes : HashMap String (List String),
}

-- The key of [n] in the innermost of the frames that has it.  The search costs the depth
-- the source nests to, so each step is counted.
export
lookupScope : Ctx -> String -> List (List (String, String)) -> Option String
lookupScope ctx n xs0 = go xs0
  where
    go [] = None
    go (frame :: rest) =
      bump ctx
      match assocFind ctx n frame
        Some k => Some k
        None => go rest

assocFind : Ctx -> String -> List (String, String) -> Option String
assocFind ctx n xs0 = go xs0
  where
    go [] = None
    go ((k, v) :: rest) =
      bump ctx
      if k == n then Some v else go rest

export
recordDef : Ctx -> String -> String -> Loc -> Unit
recordDef ctx key uri loc =
  pushDef ctx key uri loc
  pushOcc ctx uri loc key

export
recordRef : Ctx -> String -> String -> Loc -> Unit
recordRef ctx key uri loc =
  pushRef ctx key uri loc
  pushOcc ctx uri loc key

-- a use of [key], written [name], whose token the parse does not locate.
export
recordLoose : Walk -> String -> String -> Unit
recordLoose w key name = pushLoose w key name None False

export
pushLoose : Walk -> String -> String -> Option Loc -> Bool -> Unit
pushLoose w key name at isBinder =
  let (first, last) = !w.ctx.span
  let use = LooseUse {
    luKey = key,
    luName = lastSegment name,
    luUri = w.uri,
    luFirst = first,
    luLast = last,
    luAt = at,
    luBinder = isBinder,
  }
  pushRow w.ctx w.ctx.looseIn w.uri use

-- a name that is written and names no binder.
export
recordInert : Walk -> String -> Unit
recordInert w name = pushLoose w inertKey name None False

export
pushRow : Ctx -> HashMap String (Ref (List a)) -> String -> a -> Unit
pushRow ctx m k row = match hmGetC ctx m k
  Some r =>
    bump ctx
    r := row :: !r
  None => hmSetC ctx m k (Ref [row])

-- a use of the name [name] of namespace [ns] at [loc].  When two imports of one rung
-- bind the name, the position names each of them.
export
recordUse : Walk -> String -> String -> Loc -> Unit
recordUse w ns name loc =
  recordRef w.ctx (resolveIn w ns name) w.uri loc
  recordClash w ns name loc

recordClash : Walk -> String -> String -> Loc -> Unit
recordClash w ns name loc = each (pushOcc w.ctx w.uri loc) (clashKeys w ns name)

-- the keys besides `resolveIn`'s that [name] is bound to.
clashKeys : Walk -> String -> String -> List String
clashKeys w ns name = match splitLast (splitOnChar '.' name)
  Some ([q], bare) => drop 1 (qualifiedKeys w [ns] q bare)
  _ => optionOr [] (hmGetC w.ctx w.clashes (scopeSlot ns name))

-- Records one declaration under [key], newest first; `defsOf` reverses.
--
-- A (uri, span) is recorded once.  `defsOfDecl` records a record's field once per
-- variant, each time at the span of the type's name, so the field `x` of
-- `A { x : Int } | B { x : Int }` comes twice, and a rename that edited one range
-- twice would corrupt the source.  The check is a hash probe and not a scan of the
-- key's list, whose cost would grow with the square of a function's clauses.
export
pushDef : Ctx -> String -> String -> Loc -> Unit
pushDef ctx key uri loc =
  let site = defSiteId key uri loc
  match hmGetC ctx ctx.defSeen site
    Some _ => ()
    None =>
      hmSetC ctx ctx.defSeen site ()
      pushDefFresh ctx key uri loc

pushDefFresh : Ctx -> String -> String -> Loc -> Unit
pushDefFresh ctx key uri loc = match hmGetC ctx ctx.defs key
  Some r =>
    bump ctx
    r := (uri, loc) :: !r
  None => hmSetC ctx ctx.defs key (Ref [(uri, loc)])

-- What tells one definition site from another: its key, file and span.
defSiteId : String -> String -> Loc -> String
defSiteId key uri (Loc _ sl sc el ec) =
  "\{key}\{sep}\{uri}\{sep}\{intToString sl}\{sep}\{intToString sc}\{sep}\{intToString el}\{sep}\{intToString ec}"

export
pushRef : Ctx -> String -> String -> Loc -> Unit
pushRef ctx key uri loc = match hmGetC ctx ctx.refs key
  Some r =>
    bump ctx
    r := (uri, loc) :: !r
  None => hmSetC ctx ctx.refs key (Ref [(uri, loc)])

export
pushOcc : Ctx -> String -> Loc -> String -> Unit
pushOcc ctx uri loc key = match hmGetC ctx ctx.occ uri
  Some r =>
    bump ctx
    r := (loc, key) :: !r
  None => hmSetC ctx ctx.occ uri (Ref [(loc, key)])

-- The key a module-level [name] of namespace [ns] denotes in this module, a dotted
-- `A.name` through the modules `A` names.
export
resolveIn : Walk -> String -> String -> String
resolveIn w ns name = optionOrElse (_ => extKey ns name) (lookupIn w ns name)

export
lookupIn : Walk -> String -> String -> Option String
lookupIn w ns name = match splitLast (splitOnChar '.' name)
  Some ([q], bare) => qualifiedKey w [ns] q bare
  _ => match hmGetC w.ctx w.names (scopeSlot ns name)
    Some k => Some k
    None => hmGetC w.ctx w.ctx.prelude (scopeSlot ns name)

-- The key of [bare] in the first module [q] names that exports it, in any of [nss].
qualifiedKey : Walk -> List String -> String -> String -> Option String
qualifiedKey w nss q bare = match qualifiedKeys w nss q bare
  key :: _ => Some key
  [] => None

-- The keys of [bare] in the modules [q] names, each once: two imports may share an
-- alias, and a name both modules declare is ambiguous.
export
qualifiedKeys : Walk -> List String -> String -> String -> List String
qualifiedKeys w nss q bare =
  let keyIn m = findMap (ns => originFor w.ctx w.me m ns bare) nss
  -- Bound: the modules one qualifier names, which is one but for a shared alias.
  -- lint-disable-next-line rule-list-as-set
  unique (filterMap keyIn (optionOr [] (hmGetC w.ctx w.aliases q)))

-- The key of the interface [name], in the namespace interfaces are in (`nsIface`).
export
resolveIface : Walk -> String -> String
resolveIface w name = resolveIn w nsIface name

-- The module that declares the interface [ifaceName] of an `impl` header, for the keys of
-- the methods the `impl` writes.  The method's name would not do: a scope has one slot for
-- it, which two interfaces with a method of that name share, and an `impl` need not import
-- it.  Nor would `nsTy`, where a type may have the interface's name.  An interface nothing
-- declares gives `?ext`, the module a use of an unknown method is keyed under (`extKey`).
export
ifaceModId : Walk -> String -> String
ifaceModId w ifaceName = keyModId (resolveIface w ifaceName)

-- an interface named by a constraint, a `requires` or a superinterface.
export
recordIfaceMention : Walk -> String -> Unit
recordIfaceMention w name =
  recordLoose w (ifaceTyKey (resolveIface w name)) name

-- A scope frame for the names [binds], each with a key of its own and recorded at its own
-- token.  The alternatives of an or-pattern bind the same name, so a name met again is
-- another site of the binder it has.
export
mkNamedFrame : Walk -> List (String, Loc) -> List (String, String)
mkNamedFrame w binds = mkNamedFrameGo w [] binds

mkNamedFrameGo : Walk ->
  List (String, String) ->
  List (String, Loc) ->
  List (String, String)
mkNamedFrameGo _ acc [] = reverse acc
-- Bound: `acc` holds the distinct names of one binding group, such as a clause's
-- parameters.
-- lint-disable-next-line rule-list-as-set
mkNamedFrameGo w acc ((n, l) :: rest) = match assocFind w.ctx n acc
  Some key =>
    recordLocal w key n l
    mkNamedFrameGo w acc rest
  None => mkNamedFrameGo w (mkOneLocal w n l :: acc) rest

recordLocal : Walk -> String -> String -> Loc -> Unit
recordLocal w key name loc =
  if startLineOf loc > 0 then
    recordDef w.ctx key w.uri (locWithUriOf w loc)
  else
    pushDef w.ctx key w.uri (locWithUriOf w loc)
    pushLoose w key name None True

mkOneLocal : Walk -> String -> Loc -> (String, String)
mkOneLocal w name loc =
  let fid = nextFresh w.ctx
  let key = "\{w.me}\{sep}local\{sep}\{name}\{sep}\{intToString fid}"
  recordLocal w key name loc
  (name, key)

export
locWithUriOf : Walk -> Loc -> Loc
locWithUriOf w l = withUri w.uri l
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitOnChar" false) (mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "bump" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "nextFresh" false) (mem "originFor" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "LooseUse" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "sep" false) (mem "nsIface" false) (mem "inertKey" false) (mem "scopeSlot" false) (mem "extKey" false) (mem "keyModId" false) (mem "ifaceTyKey" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "withUri" false) (mem "lastSegment" false) (mem "startLineOf" false))))
(DData Public "Walk" () ((variant "Walk" (ConNamed (field "ctx" (TyCon "Ctx")) (field "me" (TyCon "String")) (field "uri" (TyCon "String")) (field "names" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "clashes" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig true "lookupScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupScope" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "frame") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "assocFind") (EVar "ctx")) (EVar "n")) (EVar "frame")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "assocFind" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "assocFind" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "recordDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig true "recordRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig true "recordLoose" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordLoose" ((PVar "w") (PVar "key") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig true "pushLoose" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Bool") (TyCon "Unit")))))))
(DFunDef false "pushLoose" ((PVar "w") (PVar "key") (PVar "name") (PVar "at") (PVar "isBinder")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "w") "ctx") "span"))) (DoLet false false (PVar "use") (ERecordCreate "LooseUse" ((fa "luKey" (EVar "key")) (fa "luName" (EApp (EVar "lastSegment") (EVar "name"))) (fa "luUri" (EFieldAccess (EVar "w") "uri")) (fa "luFirst" (EVar "first")) (fa "luLast" (EVar "last")) (fa "luAt" (EVar "at")) (fa "luBinder" (EVar "isBinder"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EFieldAccess (EVar "w") "ctx") "looseIn")) (EFieldAccess (EVar "w") "uri")) (EVar "use")))))
(DTypeSig true "recordInert" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordInert" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "inertKey")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig true "pushRow" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyCon "Unit"))))))
(DFunDef false "pushRow" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (EApp (EVar "Ref") (EListLit (EVar "row")))))))
(DTypeSig true "recordUse" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordUse" ((PVar "w") (PVar "ns") (PVar "name") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "ns")) (EVar "name"))) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClash") (EVar "w")) (EVar "ns")) (EVar "name")) (EVar "loc")))))
(DTypeSig false "recordClash" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordClash" ((PVar "w") (PVar "ns") (PVar "name") (PVar "loc")) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "pushOcc") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (EApp (EApp (EApp (EVar "clashKeys") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "clashKeys" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clashKeys" ((PVar "w") (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare")))) (arm PWild () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "clashes")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name")))))))
(DTypeSig true "pushDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "defSiteId") (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDefFresh") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))))))))
(DTypeSig false "pushDefFresh" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDefFresh" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig false "defSiteId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))
(DFunDef false "defSiteId" ((PVar "key") (PVar "uri") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig true "pushRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig true "pushOcc" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushOcc" ((PVar "ctx") (PVar "uri") (PVar "loc") (PVar "key")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "loc") (EVar "key")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "loc") (EVar "key"))))))))
(DTypeSig true "resolveIn" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "resolveIn" ((PVar "w") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "extKey") (EVar "ns")) (EVar "name")))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "lookupIn" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupIn" ((PVar "w") (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EApp (EApp (EVar "qualifiedKey") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare"))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "names")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EFieldAccess (EVar "w") "ctx") "prelude")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))))))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "qualifiedKey" ((PVar "w") (PVar "nss") (PVar "q") (PVar "bare")) (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EVar "nss")) (EVar "q")) (EVar "bare")) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Some") (EVar "key"))) (arm (PList) () (EVar "None"))))
(DTypeSig true "qualifiedKeys" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "qualifiedKeys" ((PVar "w") (PVar "nss") (PVar "q") (PVar "bare")) (EBlock (DoLet false true (PVar "keyIn") (ELam ((PVar "m")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "me")) (EVar "m")) (EVar "ns")) (EVar "bare")))) (EVar "nss")))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (EVar "keyIn")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "aliases")) (EVar "q"))))))))
(DTypeSig true "resolveIface" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "resolveIface" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsIface")) (EVar "name")))
(DTypeSig true "ifaceModId" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceModId" ((PVar "w") (PVar "ifaceName")) (EApp (EVar "keyModId") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "ifaceName"))))
(DTypeSig true "recordIfaceMention" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordIfaceMention" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "name")))) (EVar "name")))
(DTypeSig true "mkNamedFrame" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkNamedFrame" ((PVar "w") (PVar "binds")) (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EListLit)) (EVar "binds")))
(DTypeSig false "mkNamedFrameGo" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "mkNamedFrameGo" (PWild (PVar "acc") (PList)) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "mkNamedFrameGo" ((PVar "w") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "assocFind") (EFieldAccess (EVar "w") "ctx")) (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "key")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "n")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EVar "acc")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "mkOneLocal") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "recordLocal" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordLocal" ((PVar "w") (PVar "key") (PVar "name") (PVar "loc")) (EIf (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "recordDef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "True"))))))
(DTypeSig false "mkOneLocal" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkOneLocal" ((PVar "w") (PVar "name") (PVar "loc")) (EBlock (DoLet false false (PVar "fid") (EApp (EVar "nextFresh") (EFieldAccess (EVar "w") "ctx"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "w") "me"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString "local"))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fid")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "loc"))) (DoExpr (ETuple (EVar "name") (EVar "key")))))
(DTypeSig true "locWithUriOf" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "locWithUriOf" ((PVar "w") (PVar "l")) (EApp (EApp (EVar "withUri") (EFieldAccess (EVar "w") "uri")) (EVar "l")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitOnChar" false) (mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "bump" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "nextFresh" false) (mem "originFor" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "LooseUse" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "sep" false) (mem "nsIface" false) (mem "inertKey" false) (mem "scopeSlot" false) (mem "extKey" false) (mem "keyModId" false) (mem "ifaceTyKey" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "withUri" false) (mem "lastSegment" false) (mem "startLineOf" false))))
(DData Public "Walk" () ((variant "Walk" (ConNamed (field "ctx" (TyCon "Ctx")) (field "me" (TyCon "String")) (field "uri" (TyCon "String")) (field "names" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "clashes" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig true "lookupScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupScope" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "frame") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "assocFind") (EVar "ctx")) (EVar "n")) (EVar "frame")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "assocFind" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "assocFind" ((PVar "ctx") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EApp (EVar "Some") (EVar "v")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "recordDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig true "recordRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushOcc") (EVar "ctx")) (EVar "uri")) (EVar "loc")) (EVar "key")))))
(DTypeSig true "recordLoose" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "recordLoose" ((PVar "w") (PVar "key") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig true "pushLoose" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Bool") (TyCon "Unit")))))))
(DFunDef false "pushLoose" ((PVar "w") (PVar "key") (PVar "name") (PVar "at") (PVar "isBinder")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "last")) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "w") "ctx") "span"))) (DoLet false false (PVar "use") (ERecordCreate "LooseUse" ((fa "luKey" (EVar "key")) (fa "luName" (EApp (EVar "lastSegment") (EVar "name"))) (fa "luUri" (EFieldAccess (EVar "w") "uri")) (fa "luFirst" (EVar "first")) (fa "luLast" (EVar "last")) (fa "luAt" (EVar "at")) (fa "luBinder" (EVar "isBinder"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushRow") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EFieldAccess (EVar "w") "ctx") "looseIn")) (EFieldAccess (EVar "w") "uri")) (EVar "use")))))
(DTypeSig true "recordInert" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordInert" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "inertKey")) (EVar "name")) (EVar "None")) (EVar "False")))
(DTypeSig true "pushRow" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyCon "Unit"))))))
(DFunDef false "pushRow" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "m")) (EVar "k")) (EApp (EVar "Ref") (EListLit (EVar "row")))))))
(DTypeSig true "recordUse" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordUse" ((PVar "w") (PVar "ns") (PVar "name") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordRef") (EFieldAccess (EVar "w") "ctx")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "ns")) (EVar "name"))) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClash") (EVar "w")) (EVar "ns")) (EVar "name")) (EVar "loc")))))
(DTypeSig false "recordClash" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordClash" ((PVar "w") (PVar "ns") (PVar "name") (PVar "loc")) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "pushOcc") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "uri")) (EVar "loc"))) (EApp (EApp (EApp (EVar "clashKeys") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "clashKeys" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clashKeys" ((PVar "w") (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare")))) (arm PWild () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "clashes")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name")))))))
(DTypeSig true "pushDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "defSiteId") (EVar "key")) (EVar "uri")) (EVar "loc"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defSeen")) (EVar "site")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDefFresh") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))))))))
(DTypeSig false "pushDefFresh" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushDefFresh" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "defs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig false "defSiteId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))
(DFunDef false "defSiteId" ((PVar "key") (PVar "uri") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig true "pushRef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "pushRef" ((PVar "ctx") (PVar "key") (PVar "uri") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "uri") (EVar "loc")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "refs")) (EVar "key")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "uri") (EVar "loc"))))))))
(DTypeSig true "pushOcc" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushOcc" ((PVar "ctx") (PVar "uri") (PVar "loc") (PVar "key")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (arm (PCon "Some" (PVar "r")) () (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "r")) (EBinOp "::" (ETuple (EVar "loc") (EVar "key")) (EUnOp "!" (EVar "r"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "occ")) (EVar "uri")) (EApp (EVar "Ref") (EListLit (ETuple (EVar "loc") (EVar "key"))))))))
(DTypeSig true "resolveIn" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "resolveIn" ((PVar "w") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "extKey") (EVar "ns")) (EVar "name")))) (EApp (EApp (EApp (EVar "lookupIn") (EVar "w")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "lookupIn" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lookupIn" ((PVar "w") (PVar "ns") (PVar "name")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple (PList (PVar "q")) (PVar "bare"))) () (EApp (EApp (EApp (EApp (EVar "qualifiedKey") (EVar "w")) (EListLit (EVar "ns"))) (EVar "q")) (EVar "bare"))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "names")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EFieldAccess (EVar "w") "ctx") "prelude")) (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))))))))
(DTypeSig false "qualifiedKey" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "qualifiedKey" ((PVar "w") (PVar "nss") (PVar "q") (PVar "bare")) (EMatch (EApp (EApp (EApp (EApp (EVar "qualifiedKeys") (EVar "w")) (EVar "nss")) (EVar "q")) (EVar "bare")) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Some") (EVar "key"))) (arm (PList) () (EVar "None"))))
(DTypeSig true "qualifiedKeys" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "qualifiedKeys" ((PVar "w") (PVar "nss") (PVar "q") (PVar "bare")) (EBlock (DoLet false true (PVar "keyIn") (ELam ((PVar "m")) (EApp (EApp (EVar "findMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "me")) (EVar "m")) (EVar "ns")) (EVar "bare")))) (EVar "nss")))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (EVar "keyIn")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "w") "ctx")) (EFieldAccess (EVar "w") "aliases")) (EVar "q"))))))))
(DTypeSig true "resolveIface" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "resolveIface" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "resolveIn") (EVar "w")) (EVar "nsIface")) (EVar "name")))
(DTypeSig true "ifaceModId" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceModId" ((PVar "w") (PVar "ifaceName")) (EApp (EVar "keyModId") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "ifaceName"))))
(DTypeSig true "recordIfaceMention" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordIfaceMention" ((PVar "w") (PVar "name")) (EApp (EApp (EApp (EVar "recordLoose") (EVar "w")) (EApp (EVar "ifaceTyKey") (EApp (EApp (EVar "resolveIface") (EVar "w")) (EVar "name")))) (EVar "name")))
(DTypeSig true "mkNamedFrame" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkNamedFrame" ((PVar "w") (PVar "binds")) (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EListLit)) (EVar "binds")))
(DTypeSig false "mkNamedFrameGo" (TyFun (TyCon "Walk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "mkNamedFrameGo" (PWild (PVar "acc") (PList)) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "mkNamedFrameGo" ((PVar "w") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "assocFind") (EFieldAccess (EVar "w") "ctx")) (EVar "n")) (EVar "acc")) (arm (PCon "Some" (PVar "key")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "n")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EVar "acc")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mkNamedFrameGo") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "mkOneLocal") (EVar "w")) (EVar "n")) (EVar "l")) (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "recordLocal" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))
(DFunDef false "recordLocal" ((PVar "w") (PVar "key") (PVar "name") (PVar "loc")) (EIf (EBinOp ">" (EApp (EVar "startLineOf") (EVar "loc")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "recordDef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushDef") (EFieldAccess (EVar "w") "ctx")) (EVar "key")) (EFieldAccess (EVar "w") "uri")) (EApp (EApp (EVar "locWithUriOf") (EVar "w")) (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushLoose") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "None")) (EVar "True"))))))
(DTypeSig false "mkOneLocal" (TyFun (TyCon "Walk") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mkOneLocal" ((PVar "w") (PVar "name") (PVar "loc")) (EBlock (DoLet false false (PVar "fid") (EApp (EVar "nextFresh") (EFieldAccess (EVar "w") "ctx"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "w") "me"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString "local"))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fid")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordLocal") (EVar "w")) (EVar "key")) (EVar "name")) (EVar "loc"))) (DoExpr (ETuple (EVar "name") (EVar "key")))))
(DTypeSig true "locWithUriOf" (TyFun (TyCon "Walk") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "locWithUriOf" ((PVar "w") (PVar "l")) (EApp (EApp (EVar "withUri") (EFieldAccess (EVar "w") "uri")) (EVar "l")))
