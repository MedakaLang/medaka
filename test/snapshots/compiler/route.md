# META
source_lines=267
stages=DESUGAR,MARK
# SOURCE
-- Dispatch evidence as a graph (`Route`, `frontend/ast.mdk`).
--
-- An instance with two prerequisites on related types makes a dictionary whose
-- parts are the same dictionaries again at every level, so a route read as a tree
-- is exponential in the depth of the type it answers for.  Read as a graph it is
-- linear.  Two rules keep it one:
--
--   * `instanceRoute` builds every `RKey`, and answers the node an equal one
--     already has, so two occurrences of one dictionary carry one `RouteId`;
--   * a reader that descends into a route answers each node with children once:
--     through `foldRoutes`, `rewriteRoute`, or a `RouteMemo` of its own.
--
-- A `RouteId` is a name inside one process, in the order nodes were first built.
-- It is never written out, printed or ordered on.

import frontend.ast.{Route(..), RouteId(..)}
import hash_map.{HashMap, new, get, insertInPlace, size}
import list.{reverse}
import string.{join}

-- ── building ────────────────────────────────────────────────────────────────

-- Every node with children this process has built, by its word and the keys of its
-- children.
internedRoutes : Ref (HashMap String Route)
internedRoutes = Ref (new ())

-- The id of every node without children: such a node is its word.
childless : RouteId
childless = RouteId 0

-- The dictionary of the instance [word], from its `requires` dictionaries and its
-- supers.
export
instanceRoute : String -> List Route -> List Route -> Route
instanceRoute word [] [] = RKey childless word [] []
instanceRoute word reqs supers =
  let key = "\{spelled word}\{childKeys reqs}|\{childKeys supers}"
  let table = !internedRoutes
  match get key table
    Some route => route
    None =>
      let route = RKey (RouteId (size table + 1)) word reqs supers
      insertInPlace key route table
      route

childKeys : List Route -> String
childKeys routes = join "" (map childKey routes)

-- Each form starts with its own letter and ends where its length or a `;` says,
-- so a list of keys reads back one way.
childKey : Route -> String
childKey (RKey _ word [] []) = "k\{spelled word}"
childKey (RKey (RouteId n) _ _ _) = "#\{intToString n};"
childKey (RDict name) = "d\{spelled name}"
childKey (RDictFwd name) = "f\{spelled name}"
childKey (RScalar name) = "s\{spelled name}"
childKey (RProj root path) =
  "p\{childKey root}\{join "." (map intToString path)};"
childKey RNone = "n"

spelled : String -> String
spelled word = "\{intToString (stringLength word)}:\{word}"

-- ── reading each node once ──────────────────────────────────────────────────

-- What a reader has answered for each node with children, for the length of one
-- traversal.  Most routes have no such node, so the table is made at the first.
export data RouteMemo a = RouteMemo (Ref (Option (HashMap Int a)))

export
routeMemo : Unit -> RouteMemo a
routeMemo () = RouteMemo (Ref None)

-- How many nodes [memo] has an answer for.
export
routeCount : RouteMemo a -> Int
routeCount (RouteMemo cell) = match !cell
  Some table => size table
  None => 0

lookupIn : RouteMemo a -> Int -> Option a
lookupIn (RouteMemo cell) n = do
  table <- !cell
  get n table

noteIn : RouteMemo a -> Int -> a -> Unit
noteIn (RouteMemo cell) n answer = match !cell
  Some table => insertInPlace n answer table
  None =>
    let table = new ()
    insertInPlace n answer table
    cell := Some table

-- [route] has children, so a reader that descends into it does so once.
export
isBranch : Route -> Bool
isBranch (RKey _ _ [] []) = False
isBranch (RKey _ _ _ _) = True
isBranch _ = False

export
routeAnswer : RouteMemo a -> Route -> Option a
routeAnswer memo (route@(RKey (RouteId n) _ _ _))
  | isBranch route = lookupIn memo n
routeAnswer _ _ = None

export
noteRoute : RouteMemo a -> Route -> a -> Unit
noteRoute memo (route@(RKey (RouteId n) _ _ _)) answer
  | isBranch route = noteIn memo n answer
noteRoute _ _ _ = ()

-- [answer route], computed for the first occurrence of a node with children and
-- read back for every later one.
export
routeOnce : RouteMemo a -> (Route -> <e> a) -> Route -> <e> a
routeOnce memo answer route
  | isBranch route = match routeAnswer memo route
    Some known => known
    None =>
      let value = answer route
      noteRoute memo route value
      value
  | otherwise = answer route

-- [visit] over every route in [routes] and below them, a route before its parts.
-- A route with children is visited at its first occurrence only; one without
-- children, at each occurrence in a route that is visited.
export
foldRoutes : (a -> Route -> a) -> a -> List Route -> a
foldRoutes visit acc0 routes =
  if any descends routes then
    fold (visitOnce (routeMemo ()) visit) acc0 routes
  else
    fold visit acc0 routes

descends : Route -> Bool
descends (RProj _ _) = True
descends route = isBranch route

visitOnce : RouteMemo Unit -> (a -> Route -> a) -> a -> Route -> a
visitOnce seen visit = go
  where
    go acc (route@(RKey _ _ reqs supers))
      | not (isBranch route) = visit acc route
      | isSome (routeAnswer seen route) = acc
      | otherwise =
        noteRoute seen route ()
        fold go (fold go (visit acc route) reqs) supers
    go acc (route@(RProj root _)) = go (visit acc route) root
    go acc route = visit acc route

-- [holds] of some route in [routes] or below them.
export
anyRoute : (Route -> Bool) -> List Route -> Bool
anyRoute holds = foldRoutes (found route => found || holds route) False

-- The words of the instances [routes] build dictionaries of, as `foldRoutes`
-- visits them.
export
routeWords : List Route -> List String
routeWords routes = reverse (foldRoutes noteWord [] routes)
  where
    noteWord words (RKey _ word _ _) = word :: words
    noteWord words _ = words

-- [route] with [leaf] applied to every part that is no instance, a projection
-- after its root.  `None` where [leaf] answers it.
export
rewriteRoute : (Route -> Option Route) -> Route -> Option Route
rewriteRoute leaf route
  | descends route = rewriteOnce (routeMemo ()) leaf route
  | isInstance route = Some route
  | otherwise = leaf route

rewriteOnce : RouteMemo (Option Route) ->
  (Route -> Option Route) ->
  Route ->
  Option Route
rewriteOnce memo leaf = go
  where
    go route = routeOnce memo rebuild route
    rebuild (route@(RKey _ _ [] [])) = Some route
    rebuild (RKey _ word reqs supers) = do
      reqs2 <- traverse go reqs
      supers2 <- traverse go supers
      Some (instanceRoute word reqs2 supers2)
    rebuild (RProj root path) = do
      root2 <- go root
      leaf (RProj root2 path)
    rebuild route = leaf route

isInstance : Route -> Bool
isInstance (RKey _ _ _ _) = True
isInstance _ = False

-- [route] with [leaf] applied as `rewriteRoute` applies it.
export
mapRoute : (Route -> Route) -> Route -> Route
mapRoute leaf route = optionOr route (rewriteRoute (r => Some (leaf r)) route)

-- The routes with children that occur more than once in [routes] and below them,
-- each node counted from the first occurrence of what holds it: the ones an
-- emitter builds once and reads again.
export
sharedRoutes : List Route -> RouteMemo Unit
sharedRoutes routes =
  let shared = routeMemo ()
  let seen = routeMemo ()
  let go route = match route
    RKey _ _ reqs supers if isBranch route =>
      if isSome (routeAnswer seen route) then
        noteRoute shared route ()
      else
        noteRoute seen route ()
        each go reqs
        each go supers
    RProj root _ => go root
    _ => ()
  each go routes
  shared

-- ── writing and reading a graph ─────────────────────────────────────────────
-- A text of a route spells each node with children once and names it by number
-- wherever it occurs again.  A node's number is how many the text had finished when
-- it finished this one, so a writer and the reader of its text agree on it, and the
-- text says nothing of `RouteId`s.

export data RoutesWritten = RoutesWritten (RouteMemo Int) (Ref Int)

export
routesWritten : Unit -> RoutesWritten
routesWritten () = RoutesWritten (routeMemo ()) (Ref 0)

-- The number of [route] when the text has spelled it.
export
writtenNumber : RoutesWritten -> Route -> Option Int
writtenNumber (RoutesWritten numbers _) route = routeAnswer numbers route

-- The text has finished [route].
export
noteWritten : RoutesWritten -> Route -> Unit
noteWritten (RoutesWritten numbers count) route =
  if isBranch route then
    noteRoute numbers route !count
    count := !count + 1

export data RoutesRead = RoutesRead (RouteMemo Route) (Ref Int)

export
routesRead : Unit -> RoutesRead
routesRead () = RoutesRead (routeMemo ()) (Ref 0)

-- The node a text calls [number].
export
readBack : RoutesRead -> Int -> Option Route
readBack (RoutesRead routes _) number = lookupIn routes number

-- [route], as the node the reader has just finished.
export
noteRead : RoutesRead -> Route -> Route
noteRead (RoutesRead routes count) route =
  if isBranch route then
    noteIn routes !count route
    count := !count + 1
  route
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true) (mem "RouteId" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "size" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig false "internedRoutes" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Route"))))
(DFunDef false "internedRoutes" () (EApp (EVar "Ref") (EApp (EVar "new") (ELit LUnit))))
(DTypeSig false "childless" (TyCon "RouteId"))
(DFunDef false "childless" () (EApp (EVar "RouteId") (ELit (LInt 0))))
(DTypeSig true "instanceRoute" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Route")))))
(DFunDef false "instanceRoute" ((PVar "word") (PList) (PList)) (EApp (EApp (EApp (EApp (EVar "RKey") (EVar "childless")) (EVar "word")) (EListLit)) (EListLit)))
(DFunDef false "instanceRoute" ((PVar "word") (PVar "reqs") (PVar "supers")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "word")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "childKeys") (EVar "reqs")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "childKeys") (EVar "supers")))) (ELit (LString "")))) (DoLet false false (PVar "table") (EUnOp "!" (EVar "internedRoutes"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "route")) () (EVar "route")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "route") (EApp (EApp (EApp (EApp (EVar "RKey") (EApp (EVar "RouteId") (EBinOp "+" (EApp (EVar "size") (EVar "table")) (ELit (LInt 1))))) (EVar "word")) (EVar "reqs")) (EVar "supers"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EVar "route")) (EVar "table"))) (DoExpr (EVar "route"))))))))
(DTypeSig false "childKeys" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "String")))
(DFunDef false "childKeys" ((PVar "routes")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "childKey")) (EVar "routes"))))
(DTypeSig false "childKey" (TyFun (TyCon "Route") (TyCon "String")))
(DFunDef false "childKey" ((PCon "RKey" PWild (PVar "word") (PList) (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "word")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RKey" (PCon "RouteId" (PVar "n")) PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ";"))))
(DFunDef false "childKey" ((PCon "RDict" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "d")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RDictFwd" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RScalar" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "s")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RProj" (PVar "root") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "p")) (EApp (EVar "$core.display") (EApp (EVar "childKey") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "path"))))) (ELit (LString ";"))))
(DFunDef false "childKey" ((PCon "RNone")) (ELit (LString "n")))
(DTypeSig false "spelled" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "spelled" ((PVar "word")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "word"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))
(DData Abstract "RouteMemo" ("a") ((variant "RouteMemo" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyVar "a"))))))) ())
(DTypeSig true "routeMemo" (TyFun (TyCon "Unit") (TyApp (TyCon "RouteMemo") (TyVar "a"))))
(DFunDef false "routeMemo" ((PLit LUnit)) (EApp (EVar "RouteMemo") (EApp (EVar "Ref") (EVar "None"))))
(DTypeSig true "routeCount" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyCon "Int")))
(DFunDef false "routeCount" ((PCon "RouteMemo" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "table")) () (EApp (EVar "size") (EVar "table"))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig false "lookupIn" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "lookupIn" ((PCon "RouteMemo" (PVar "cell")) (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "cell"))) (ELam ((PVar "table")) (EApp (EApp (EVar "get") (EVar "n")) (EVar "table")))))
(DTypeSig false "noteIn" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "noteIn" ((PCon "RouteMemo" (PVar "cell")) (PVar "n") (PVar "answer")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "answer")) (EVar "table"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "table") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "answer")) (EVar "table"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "table"))))))))
(DTypeSig true "isBranch" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isBranch" ((PCon "RKey" PWild PWild (PList) (PList))) (EVar "False"))
(DFunDef false "isBranch" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBranch" (PWild) (EVar "False"))
(DTypeSig true "routeAnswer" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "routeAnswer" ((PVar "memo") (PAs "route" (PCon "RKey" (PCon "RouteId" (PVar "n")) PWild PWild PWild))) (EIf (EApp (EVar "isBranch") (EVar "route")) (EApp (EApp (EVar "lookupIn") (EVar "memo")) (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "routeAnswer" (PWild PWild) (EVar "None"))
(DTypeSig true "noteRoute" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Route") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "noteRoute" ((PVar "memo") (PAs "route" (PCon "RKey" (PCon "RouteId" (PVar "n")) PWild PWild PWild)) (PVar "answer")) (EIf (EApp (EVar "isBranch") (EVar "route")) (EApp (EApp (EApp (EVar "noteIn") (EVar "memo")) (EVar "n")) (EVar "answer")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "noteRoute" (PWild PWild PWild) (ELit LUnit))
(DTypeSig true "routeOnce" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "routeOnce" ((PVar "memo") (PVar "answer") (PVar "route")) (EIf (EApp (EVar "isBranch") (EVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EVar "memo")) (EVar "route")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "value") (EApp (EVar "answer") (EVar "route"))) (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "memo")) (EVar "route")) (EVar "value"))) (DoExpr (EVar "value"))))) (EIf (EVar "otherwise") (EApp (EVar "answer") (EVar "route")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "foldRoutes" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Route") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyVar "a")))))
(DFunDef false "foldRoutes" ((PVar "visit") (PVar "acc0") (PVar "routes")) (EIf (EApp (EApp (EVar "any") (EVar "descends")) (EVar "routes")) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "visitOnce") (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "visit"))) (EVar "acc0")) (EVar "routes")) (EApp (EApp (EApp (EVar "fold") (EVar "visit")) (EVar "acc0")) (EVar "routes"))))
(DTypeSig false "descends" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "descends" ((PCon "RProj" PWild PWild)) (EVar "True"))
(DFunDef false "descends" ((PVar "route")) (EApp (EVar "isBranch") (EVar "route")))
(DTypeSig false "visitOnce" (TyFun (TyApp (TyCon "RouteMemo") (TyCon "Unit")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Route") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "Route") (TyVar "a"))))))
(DFunDef false "visitOnce" ((PVar "seen") (PVar "visit")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PAs "route" (PCon "RKey" PWild PWild (PVar "reqs") (PVar "supers")))) (EIf (EApp (EVar "not") (EApp (EVar "isBranch") (EVar "route"))) (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EVar "seen")) (EVar "route"))) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "seen")) (EVar "route")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "go")) (EApp (EApp (EApp (EVar "fold") (EVar "go")) (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route"))) (EVar "reqs"))) (EVar "supers")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (clause ((PVar "acc") (PAs "route" (PCon "RProj" (PVar "root") PWild))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route"))) (EVar "root"))) (clause ((PVar "acc") (PVar "route")) (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route"))))) (EVar "go")))
(DTypeSig true "anyRoute" (TyFun (TyFun (TyCon "Route") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool"))))
(DFunDef false "anyRoute" ((PVar "holds")) (EApp (EApp (EVar "foldRoutes") (ELam ((PVar "found") (PVar "route")) (EBinOp "||" (EVar "found") (EApp (EVar "holds") (EVar "route"))))) (EVar "False")))
(DTypeSig true "routeWords" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeWords" ((PVar "routes")) (ELetGroup ((lgb "noteWord" (clause ((PVar "words") (PCon "RKey" PWild (PVar "word") PWild PWild)) (EBinOp "::" (EVar "word") (EVar "words"))) (clause ((PVar "words") PWild) (EVar "words")))) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "foldRoutes") (EVar "noteWord")) (EListLit)) (EVar "routes")))))
(DTypeSig true "rewriteRoute" (TyFun (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "rewriteRoute" ((PVar "leaf") (PVar "route")) (EIf (EApp (EVar "descends") (EVar "route")) (EApp (EApp (EApp (EVar "rewriteOnce") (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "leaf")) (EVar "route")) (EIf (EApp (EVar "isInstance") (EVar "route")) (EApp (EVar "Some") (EVar "route")) (EIf (EVar "otherwise") (EApp (EVar "leaf") (EVar "route")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "rewriteOnce" (TyFun (TyApp (TyCon "RouteMemo") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))))))
(DFunDef false "rewriteOnce" ((PVar "memo") (PVar "leaf")) (ELetGroup ((lgb "go" (clause ((PVar "route")) (EApp (EApp (EApp (EVar "routeOnce") (EVar "memo")) (EVar "rebuild")) (EVar "route")))) (lgb "rebuild" (clause ((PAs "route" (PCon "RKey" PWild PWild (PList) (PList)))) (EApp (EVar "Some") (EVar "route"))) (clause ((PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "supers"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "go")) (EVar "reqs"))) (ELam ((PVar "reqs2")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "go")) (EVar "supers"))) (ELam ((PVar "supers2")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EVar "reqs2")) (EVar "supers2")))))))) (clause ((PCon "RProj" (PVar "root") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "root"))) (ELam ((PVar "root2")) (EApp (EVar "leaf") (EApp (EApp (EVar "RProj") (EVar "root2")) (EVar "path")))))) (clause ((PVar "route")) (EApp (EVar "leaf") (EVar "route"))))) (EVar "go")))
(DTypeSig false "isInstance" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isInstance" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isInstance" (PWild) (EVar "False"))
(DTypeSig true "mapRoute" (TyFun (TyFun (TyCon "Route") (TyCon "Route")) (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "mapRoute" ((PVar "leaf") (PVar "route")) (EApp (EApp (EVar "optionOr") (EVar "route")) (EApp (EApp (EVar "rewriteRoute") (ELam ((PVar "r")) (EApp (EVar "Some") (EApp (EVar "leaf") (EVar "r"))))) (EVar "route"))))
(DTypeSig true "sharedRoutes" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "RouteMemo") (TyCon "Unit"))))
(DFunDef false "sharedRoutes" ((PVar "routes")) (EBlock (DoLet false false (PVar "shared") (EApp (EVar "routeMemo") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "routeMemo") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "route")) (EMatch (EVar "route") (arm (PCon "RKey" PWild PWild (PVar "reqs") (PVar "supers")) ((GBool (EApp (EVar "isBranch") (EVar "route")))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EVar "seen")) (EVar "route"))) (EApp (EApp (EApp (EVar "noteRoute") (EVar "shared")) (EVar "route")) (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "seen")) (EVar "route")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (EVar "go")) (EVar "reqs"))) (DoExpr (EApp (EApp (EVar "each") (EVar "go")) (EVar "supers")))))) (arm (PCon "RProj" (PVar "root") PWild) () (EApp (EVar "go") (EVar "root"))) (arm PWild () (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "each") (EVar "go")) (EVar "routes"))) (DoExpr (EVar "shared"))))
(DData Abstract "RoutesWritten" () ((variant "RoutesWritten" (ConPos (TyApp (TyCon "RouteMemo") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "routesWritten" (TyFun (TyCon "Unit") (TyCon "RoutesWritten")))
(DFunDef false "routesWritten" ((PLit LUnit)) (EApp (EApp (EVar "RoutesWritten") (EApp (EVar "routeMemo") (ELit LUnit))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "writtenNumber" (TyFun (TyCon "RoutesWritten") (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "writtenNumber" ((PCon "RoutesWritten" (PVar "numbers") PWild) (PVar "route")) (EApp (EApp (EVar "routeAnswer") (EVar "numbers")) (EVar "route")))
(DTypeSig true "noteWritten" (TyFun (TyCon "RoutesWritten") (TyFun (TyCon "Route") (TyCon "Unit"))))
(DFunDef false "noteWritten" ((PCon "RoutesWritten" (PVar "numbers") (PVar "count")) (PVar "route")) (EIf (EApp (EVar "isBranch") (EVar "route")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "numbers")) (EVar "route")) (EUnOp "!" (EVar "count")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (EBinOp "+" (EUnOp "!" (EVar "count")) (ELit (LInt 1)))))) (ELit LUnit)))
(DData Abstract "RoutesRead" () ((variant "RoutesRead" (ConPos (TyApp (TyCon "RouteMemo") (TyCon "Route")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "routesRead" (TyFun (TyCon "Unit") (TyCon "RoutesRead")))
(DFunDef false "routesRead" ((PLit LUnit)) (EApp (EApp (EVar "RoutesRead") (EApp (EVar "routeMemo") (ELit LUnit))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "readBack" (TyFun (TyCon "RoutesRead") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "readBack" ((PCon "RoutesRead" (PVar "routes") PWild) (PVar "number")) (EApp (EApp (EVar "lookupIn") (EVar "routes")) (EVar "number")))
(DTypeSig true "noteRead" (TyFun (TyCon "RoutesRead") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "noteRead" ((PCon "RoutesRead" (PVar "routes") (PVar "count")) (PVar "route")) (EBlock (DoExpr (EIf (EApp (EVar "isBranch") (EVar "route")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteIn") (EVar "routes")) (EUnOp "!" (EVar "count"))) (EVar "route"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (EBinOp "+" (EUnOp "!" (EVar "count")) (ELit (LInt 1)))))) (ELit LUnit))) (DoExpr (EVar "route"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true) (mem "RouteId" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "size" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig false "internedRoutes" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Route"))))
(DFunDef false "internedRoutes" () (EApp (EVar "Ref") (EApp (EVar "new") (ELit LUnit))))
(DTypeSig false "childless" (TyCon "RouteId"))
(DFunDef false "childless" () (EApp (EVar "RouteId") (ELit (LInt 0))))
(DTypeSig true "instanceRoute" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Route")))))
(DFunDef false "instanceRoute" ((PVar "word") (PList) (PList)) (EApp (EApp (EApp (EApp (EVar "RKey") (EVar "childless")) (EVar "word")) (EListLit)) (EListLit)))
(DFunDef false "instanceRoute" ((PVar "word") (PVar "reqs") (PVar "supers")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "word")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "childKeys") (EVar "reqs")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "childKeys") (EVar "supers")))) (ELit (LString "")))) (DoLet false false (PVar "table") (EUnOp "!" (EVar "internedRoutes"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "route")) () (EVar "route")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "route") (EApp (EApp (EApp (EApp (EVar "RKey") (EApp (EVar "RouteId") (EBinOp "+" (EApp (EVar "size") (EVar "table")) (ELit (LInt 1))))) (EVar "word")) (EVar "reqs")) (EVar "supers"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EVar "route")) (EVar "table"))) (DoExpr (EVar "route"))))))))
(DTypeSig false "childKeys" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "String")))
(DFunDef false "childKeys" ((PVar "routes")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "childKey")) (EVar "routes"))))
(DTypeSig false "childKey" (TyFun (TyCon "Route") (TyCon "String")))
(DFunDef false "childKey" ((PCon "RKey" PWild (PVar "word") (PList) (PList))) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "word")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RKey" (PCon "RouteId" (PVar "n")) PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ";"))))
(DFunDef false "childKey" ((PCon "RDict" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "d")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RDictFwd" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RScalar" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "s")) (EApp (EVar "$core.display") (EApp (EVar "spelled") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "childKey" ((PCon "RProj" (PVar "root") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "p")) (EApp (EVar "$core.display") (EApp (EVar "childKey") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "path"))))) (ELit (LString ";"))))
(DFunDef false "childKey" ((PCon "RNone")) (ELit (LString "n")))
(DTypeSig false "spelled" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "spelled" ((PVar "word")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "word"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))
(DData Abstract "RouteMemo" ("a") ((variant "RouteMemo" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyVar "a"))))))) ())
(DTypeSig true "routeMemo" (TyFun (TyCon "Unit") (TyApp (TyCon "RouteMemo") (TyVar "a"))))
(DFunDef false "routeMemo" ((PLit LUnit)) (EApp (EVar "RouteMemo") (EApp (EVar "Ref") (EVar "None"))))
(DTypeSig true "routeCount" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyCon "Int")))
(DFunDef false "routeCount" ((PCon "RouteMemo" (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "table")) () (EApp (EVar "size") (EVar "table"))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig false "lookupIn" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "lookupIn" ((PCon "RouteMemo" (PVar "cell")) (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "cell"))) (ELam ((PVar "table")) (EApp (EApp (EVar "get") (EVar "n")) (EVar "table")))))
(DTypeSig false "noteIn" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "noteIn" ((PCon "RouteMemo" (PVar "cell")) (PVar "n") (PVar "answer")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "answer")) (EVar "table"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "table") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "answer")) (EVar "table"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "table"))))))))
(DTypeSig true "isBranch" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isBranch" ((PCon "RKey" PWild PWild (PList) (PList))) (EVar "False"))
(DFunDef false "isBranch" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isBranch" (PWild) (EVar "False"))
(DTypeSig true "routeAnswer" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "routeAnswer" ((PVar "memo") (PAs "route" (PCon "RKey" (PCon "RouteId" (PVar "n")) PWild PWild PWild))) (EIf (EApp (EVar "isBranch") (EVar "route")) (EApp (EApp (EVar "lookupIn") (EVar "memo")) (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "routeAnswer" (PWild PWild) (EVar "None"))
(DTypeSig true "noteRoute" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyCon "Route") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "noteRoute" ((PVar "memo") (PAs "route" (PCon "RKey" (PCon "RouteId" (PVar "n")) PWild PWild PWild)) (PVar "answer")) (EIf (EApp (EVar "isBranch") (EVar "route")) (EApp (EApp (EApp (EVar "noteIn") (EVar "memo")) (EVar "n")) (EVar "answer")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "noteRoute" (PWild PWild PWild) (ELit LUnit))
(DTypeSig true "routeOnce" (TyFun (TyApp (TyCon "RouteMemo") (TyVar "a")) (TyFun (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "routeOnce" ((PVar "memo") (PVar "answer") (PVar "route")) (EIf (EApp (EVar "isBranch") (EVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EVar "memo")) (EVar "route")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "value") (EApp (EVar "answer") (EVar "route"))) (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "memo")) (EVar "route")) (EVar "value"))) (DoExpr (EVar "value"))))) (EIf (EVar "otherwise") (EApp (EVar "answer") (EVar "route")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "foldRoutes" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Route") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyVar "a")))))
(DFunDef false "foldRoutes" ((PVar "visit") (PVar "acc0") (PVar "routes")) (EIf (EApp (EApp (EDictApp "any") (EVar "descends")) (EVar "routes")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "visitOnce") (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "visit"))) (EVar "acc0")) (EVar "routes")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "visit")) (EVar "acc0")) (EVar "routes"))))
(DTypeSig false "descends" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "descends" ((PCon "RProj" PWild PWild)) (EVar "True"))
(DFunDef false "descends" ((PVar "route")) (EApp (EVar "isBranch") (EVar "route")))
(DTypeSig false "visitOnce" (TyFun (TyApp (TyCon "RouteMemo") (TyCon "Unit")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Route") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "Route") (TyVar "a"))))))
(DFunDef false "visitOnce" ((PVar "seen") (PVar "visit")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PAs "route" (PCon "RKey" PWild PWild (PVar "reqs") (PVar "supers")))) (EIf (EApp (EVar "not") (EApp (EVar "isBranch") (EVar "route"))) (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EVar "seen")) (EVar "route"))) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "seen")) (EVar "route")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "go")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "go")) (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route"))) (EVar "reqs"))) (EVar "supers")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (clause ((PVar "acc") (PAs "route" (PCon "RProj" (PVar "root") PWild))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route"))) (EVar "root"))) (clause ((PVar "acc") (PVar "route")) (EApp (EApp (EVar "visit") (EVar "acc")) (EVar "route"))))) (EVar "go")))
(DTypeSig true "anyRoute" (TyFun (TyFun (TyCon "Route") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool"))))
(DFunDef false "anyRoute" ((PVar "holds")) (EApp (EApp (EVar "foldRoutes") (ELam ((PVar "found") (PVar "route")) (EBinOp "||" (EVar "found") (EApp (EVar "holds") (EVar "route"))))) (EVar "False")))
(DTypeSig true "routeWords" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeWords" ((PVar "routes")) (ELetGroup ((lgb "noteWord" (clause ((PVar "words") (PCon "RKey" PWild (PVar "word") PWild PWild)) (EBinOp "::" (EVar "word") (EVar "words"))) (clause ((PVar "words") PWild) (EVar "words")))) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "foldRoutes") (EVar "noteWord")) (EListLit)) (EVar "routes")))))
(DTypeSig true "rewriteRoute" (TyFun (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "rewriteRoute" ((PVar "leaf") (PVar "route")) (EIf (EApp (EVar "descends") (EVar "route")) (EApp (EApp (EApp (EVar "rewriteOnce") (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "leaf")) (EVar "route")) (EIf (EApp (EVar "isInstance") (EVar "route")) (EApp (EVar "Some") (EVar "route")) (EIf (EVar "otherwise") (EApp (EVar "leaf") (EVar "route")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "rewriteOnce" (TyFun (TyApp (TyCon "RouteMemo") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))))))
(DFunDef false "rewriteOnce" ((PVar "memo") (PVar "leaf")) (ELetGroup ((lgb "go" (clause ((PVar "route")) (EApp (EApp (EApp (EVar "routeOnce") (EVar "memo")) (EVar "rebuild")) (EVar "route")))) (lgb "rebuild" (clause ((PAs "route" (PCon "RKey" PWild PWild (PList) (PList)))) (EApp (EVar "Some") (EVar "route"))) (clause ((PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "supers"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "go")) (EVar "reqs"))) (ELam ((PVar "reqs2")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "go")) (EVar "supers"))) (ELam ((PVar "supers2")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EVar "reqs2")) (EVar "supers2")))))))) (clause ((PCon "RProj" (PVar "root") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "root"))) (ELam ((PVar "root2")) (EApp (EVar "leaf") (EApp (EApp (EVar "RProj") (EVar "root2")) (EVar "path")))))) (clause ((PVar "route")) (EApp (EVar "leaf") (EVar "route"))))) (EVar "go")))
(DTypeSig false "isInstance" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isInstance" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isInstance" (PWild) (EVar "False"))
(DTypeSig true "mapRoute" (TyFun (TyFun (TyCon "Route") (TyCon "Route")) (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "mapRoute" ((PVar "leaf") (PVar "route")) (EApp (EApp (EVar "optionOr") (EVar "route")) (EApp (EApp (EVar "rewriteRoute") (ELam ((PVar "r")) (EApp (EVar "Some") (EApp (EVar "leaf") (EVar "r"))))) (EVar "route"))))
(DTypeSig true "sharedRoutes" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "RouteMemo") (TyCon "Unit"))))
(DFunDef false "sharedRoutes" ((PVar "routes")) (EBlock (DoLet false false (PVar "shared") (EApp (EVar "routeMemo") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "routeMemo") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "route")) (EMatch (EVar "route") (arm (PCon "RKey" PWild PWild (PVar "reqs") (PVar "supers")) ((GBool (EApp (EVar "isBranch") (EVar "route")))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EVar "seen")) (EVar "route"))) (EApp (EApp (EApp (EVar "noteRoute") (EVar "shared")) (EVar "route")) (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "seen")) (EVar "route")) (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "go")) (EVar "reqs"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "go")) (EVar "supers")))))) (arm (PCon "RProj" (PVar "root") PWild) () (EApp (EVar "go") (EVar "root"))) (arm PWild () (ELit LUnit))))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "go")) (EVar "routes"))) (DoExpr (EVar "shared"))))
(DData Abstract "RoutesWritten" () ((variant "RoutesWritten" (ConPos (TyApp (TyCon "RouteMemo") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "routesWritten" (TyFun (TyCon "Unit") (TyCon "RoutesWritten")))
(DFunDef false "routesWritten" ((PLit LUnit)) (EApp (EApp (EVar "RoutesWritten") (EApp (EVar "routeMemo") (ELit LUnit))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "writtenNumber" (TyFun (TyCon "RoutesWritten") (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "writtenNumber" ((PCon "RoutesWritten" (PVar "numbers") PWild) (PVar "route")) (EApp (EApp (EVar "routeAnswer") (EVar "numbers")) (EVar "route")))
(DTypeSig true "noteWritten" (TyFun (TyCon "RoutesWritten") (TyFun (TyCon "Route") (TyCon "Unit"))))
(DFunDef false "noteWritten" ((PCon "RoutesWritten" (PVar "numbers") (PVar "count")) (PVar "route")) (EIf (EApp (EVar "isBranch") (EVar "route")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EVar "numbers")) (EVar "route")) (EUnOp "!" (EDictApp "count")))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (EBinOp "+" (EUnOp "!" (EDictApp "count")) (ELit (LInt 1)))))) (ELit LUnit)))
(DData Abstract "RoutesRead" () ((variant "RoutesRead" (ConPos (TyApp (TyCon "RouteMemo") (TyCon "Route")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "routesRead" (TyFun (TyCon "Unit") (TyCon "RoutesRead")))
(DFunDef false "routesRead" ((PLit LUnit)) (EApp (EApp (EVar "RoutesRead") (EApp (EVar "routeMemo") (ELit LUnit))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "readBack" (TyFun (TyCon "RoutesRead") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "readBack" ((PCon "RoutesRead" (PVar "routes") PWild) (PVar "number")) (EApp (EApp (EVar "lookupIn") (EVar "routes")) (EVar "number")))
(DTypeSig true "noteRead" (TyFun (TyCon "RoutesRead") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "noteRead" ((PCon "RoutesRead" (PVar "routes") (PVar "count")) (PVar "route")) (EBlock (DoExpr (EIf (EApp (EVar "isBranch") (EVar "route")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteIn") (EVar "routes")) (EUnOp "!" (EDictApp "count"))) (EVar "route"))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (EBinOp "+" (EUnOp "!" (EDictApp "count")) (ELit (LInt 1)))))) (ELit LUnit))) (DoExpr (EVar "route"))))
