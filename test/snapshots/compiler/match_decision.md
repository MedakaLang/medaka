# META
source_lines=406
stages=DESUGAR,MARK
# SOURCE
-- A compiled match apart from the matrix its tree is made from
-- (`ir.core_ir_lower.compileTree`): the site its misses raise, its size, and its
-- patterns as Core holds them.

import frontend.ast.{
  Addr(..), Arm(..), Expr(..), Guard(..), Lit(..), Loc(..), Pat(..),
  RecPatField(..), guardHasOr, noBinderId, noDeclLoc, orCandidates,
  patBoundNames
}
import ir.core_ir.{CArm(..), CExpr(..), CTBranch(..), CTree(..), FailSite(..)}
import ir.core_walk.{foldKids, guardBinders, patBinders}
import list.{zip}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omInsert, omKeys, omLookup}
import support.util.{isEmptyL, listLen, reverseL}

-- The (pattern, guards) rows a match arm stands for, in try order: one for each
-- candidate of the pattern.  A failing guard moves to the next row, so a guard
-- re-runs under each matching alternative before control leaves the arm.
export
armCandidates : Pat -> List Guard -> List (Pat, List Guard)
armCandidates pat guards =
  let guards' = guardsOverValues guards
  map (p => (p, guards')) (orCandidates pat)

-- [guards] with no or-pattern in a guard bind.  `p | q <- e` tries [p] and then [q]
-- on one value of [e], so it becomes a match over [e] that answers with what the
-- pattern binds, in a list that is empty when no alternative passes.  The guards
-- after it are tried under each alternative a value matches: they move into the
-- match, where each alternative has its copy, unless no value matches two.  When a
-- guard among them has an or-pattern too, the alternatives call one function of the
-- pattern's names instead: copies of copies double with each such guard.
guardsOverValues : List Guard -> List Guard
guardsOverValues [] = []
guardsOverValues (g :: gs)
  | (GBind p e) <- g, guardHasOr g =
    let (inside, after) =
      if noneOverlap (orCandidates p) then ([], gs) else (gs, [])
    let names =
      omKeys
        (omFromNames (patBoundNames p ++ flatMap guardNames inside) omEmpty)
    let value =
      if any guardHasOr inside then
        let own = omKeys (omFromNames (patBoundNames p) omEmpty)
        let rest =
          ELam
            [unitOrTuple (PLit LUnit) PTuple (map varPat own)]
            (EMatch (ELit LUnit) [
              Arm PWild inside (foundOf names),
              Arm PWild [] (EListLit []),
            ])
        let call =
          EApp (EVar restVar) (unitOrTuple (ELit LUnit) ETuple (map EVar own))
        GBind
          (foundPat names)
          (ELet
            noDeclLoc
            False
            (varPat restVar)
            rest
            (EMatch e [
              Arm p [GBind (foundPat names) call] (foundOf names),
              Arm PWild [] (EListLit []),
            ]))
      else if isEmptyL names then
        GBool
          (EMatch e [
            Arm p inside (ELit (LBool True)),
            Arm PWild [] (ELit (LBool False)),
          ])
      else
        GBind
          (foundPat names)
          (EMatch e [
            Arm p inside (foundOf names),
            Arm PWild [] (EListLit []),
          ])
    value :: guardsOverValues after
  | otherwise = g :: guardsOverValues gs

-- Whether it is plain from the patterns that no value matches two of them.
noneOverlap : List Pat -> Bool
noneOverlap [] = True
noneOverlap (p :: ps) = all (apart p) ps && noneOverlap ps

apart : Pat -> Pat -> Bool
apart (PLoc _ p) q = apart p q
apart p (PLoc _ q) = apart p q
apart (PAs _ _ _ p) q = apart p q
apart p (PAs _ _ _ q) = apart p q
apart (PLit a) (PLit b) = litsApart a b
apart (PCon c _ ps) (PCon d _ qs) = c /= d || anyApart ps qs
apart (PTuple ps) (PTuple qs) = anyApart ps qs
apart (PCons p ps) (PCons q qs) = apart p q || apart ps qs
apart (PCons _ _) (PList []) = True
apart (PList []) (PCons _ _) = True
apart (PList ps) (PList qs) = listLen ps /= listLen qs || anyApart ps qs
-- Any other pair, whose patterns are of two kinds or say nothing apart.
-- lint-disable-next-line rule-walker-wildcard
apart _ _ = False

anyApart : List Pat -> List Pat -> Bool
anyApart ps qs = any ((p, q) => apart p q) (zip ps qs)

-- Literals of two kinds may still be one value: `b'a'` and `97` are.
litsApart : Lit -> Lit -> Bool
litsApart (LInt a) (LInt b) = a /= b
litsApart (LByte a) (LByte b) = a /= b
litsApart (LString a) (LString b) = a /= b
litsApart (LChar a) (LChar b) = a /= b
litsApart (LBool a) (LBool b) = a /= b
litsApart _ _ = False

guardNames : Guard -> List String
guardNames (GBind p _) = patBoundNames p
guardNames (GBool _) = []

-- The names a chain of guards binds, as the value that hands them on when it passes,
-- and the pattern that takes them.
foundOf : List String -> Expr
foundOf names = EListLit [unitOrTuple (ELit LUnit) ETuple (map EVar names)]

foundPat : List String -> Pat
foundPat names = PList [unitOrTuple (PLit LUnit) PTuple (map varPat names)]

varPat : String -> Pat
varPat x = PVar x noDeclLoc noBinderId

-- The function of the guards after an or-pattern's, called by each alternative.  No
-- expression of the program is inside its scope and outside its body but the bind's
-- own, which cannot name it.
restVar : String
restVar = "$guards"

unitOrTuple : a -> (List a -> a) -> List a -> a
unitOrTuple unit _ [] = unit
unitOrTuple _ _ [x] = x
unitOrTuple _ tuple xs = tuple xs

-- [t] with every miss leaf raising [site].
export
withFailSite : FailSite -> CTree -> CTree
withFailSite site (CTFail _) = CTFail site
withFailSite _ (CTLeaf i) = CTLeaf i
withFailSite site (CTGuard i t) = CTGuard i (withFailSite site t)
withFailSite site (CTSwitch bs d) =
  CTSwitch (map (failSiteBranch site) bs) (withFailSite site d)
withFailSite site (CTDrop t) = CTDrop (withFailSite site t)

failSiteBranch : FailSite -> CTBranch -> CTBranch
failSiteBranch site (CTBranch h t) = CTBranch h (withFailSite site t)

-- The site [t]'s misses raise (every miss leaf of one tree carries the same one);
-- an unlocated `NoArm` when it has none.
export
treeFailSite : CTree -> FailSite
treeFailSite t = match treeFailSiteOpt t
  Some s => s
  None => NoArm noDeclLoc

export
treeFailSiteOpt : CTree -> Option FailSite
treeFailSiteOpt (CTFail s) = Some s
treeFailSiteOpt (CTLeaf _) = None
treeFailSiteOpt (CTGuard _ t) = treeFailSiteOpt t
treeFailSiteOpt (CTSwitch bs d) = match firstBranchFailSite bs
  Some s => Some s
  None => treeFailSiteOpt d
treeFailSiteOpt (CTDrop t) = treeFailSiteOpt t

firstBranchFailSite : List CTBranch -> Option FailSite
firstBranchFailSite [] = None
firstBranchFailSite ((CTBranch _ t) :: rest) = match treeFailSiteOpt t
  Some s => Some s
  None => firstBranchFailSite rest

-- ── the size of a decision ──────────────────────────────────────────────────
-- A tree discriminates the leftmost column first and copies each row with a
-- wildcard there under every head of the column, so rows that test different
-- columns double it row by row: eight rows of a wide tuple can take millions of
-- nodes.  Arms whose tree passes `treeBound` are cut.  The arms before the cut get
-- a tree of their own, closed by a wildcard arm whose body is the decision over
-- the arms after it.  A value reaches that arm when no earlier arm takes it, guards
-- included, which is when the arms after the cut are to be tried, so the first arm
-- that matches is the same one.  An engine emits an arm's body once however many
-- leaves select it (`sharedArms`), so the parts add up and are not multiplied.  The
-- scrutinee is evaluated once: a part reads it from variables.

-- The decision of [arms] over [scrut].  [within] is the tree of some arms when it
-- takes no more than so many nodes, and [whole] is their tree whatever it takes.
export
boundedDecision : (Int -> List CArm -> Option CTree) ->
  (List CArm -> CTree) ->
  CExpr ->
  List CArm ->
  CExpr
boundedDecision within whole scrut arms = match boundedTree within arms
  Some tree => CDecision scrut arms tree
  None => overScrutinee scrut (known => cutDecision within whole known arms)

-- How many nodes the tree of [arms] may take, by the size of their patterns.  A
-- tree with one column to test, or with no wildcard above a test, stays far below.
treeBound : List CArm -> Int
treeBound arms = fold (acc arm => acc + 16 * patSize (carmPat arm)) 256 arms

patSize : Pat -> Int
patSize (PVar _ _ _ | PWild) = 1
patSize (PLit _ | PRng _ _ _) = 1
patSize (PCon _ _ ps) = fold (acc p => acc + patSize p) 1 ps
patSize (PCons h t) = 1 + patSize h + patSize t
patSize (PTuple ps | PList ps | POr ps) = fold (acc p => acc + patSize p) 1 ps
patSize (PAs _ _ _ p) = patSize p
patSize (PRec _ _ _ _) = 1
patSize (PAnn p _ | PLoc _ p) = patSize p

-- The pattern of an arm.
export
carmPat : CArm -> Pat
carmPat (CArm pat _ _) = pat
carmPat (CArmAlt pat _ _) = pat

boundedTree : (Int -> List CArm -> Option CTree) -> List CArm -> Option CTree
boundedTree within arms = within (treeBound arms) arms

-- [arms] over a scrutinee that may be read more than once, where one tree takes too
-- many nodes.  An arm is not parted from the candidates that name it, so a single
-- arm keeps its tree whatever it takes.  A part is looked for from its first arm on,
-- and no step reads the arms after it, so the work grows with the arms.
cutDecision : (Int -> List CArm -> Option CTree) ->
  (List CArm -> CTree) ->
  CExpr ->
  List CArm ->
  CExpr
cutDecision within whole known = go 0
  where
    -- [arms] are what is left once [dropped] arms are in earlier parts.
    go dropped arms =
      let (first, rest) = longestBounded within dropped arms
      match rest
        [] => CDecision known first (whole first)
        _ =>
          let after = go (dropped + listLen first) rest
          let part = first ++ [CArm PWild [] after]
          CDecision known part (whole part)

-- [arms] cut after as many of their bodies as have a tree in bounds, tried in
-- powers of two, and after one when that has none.  The first part names its arms
-- by their place in it.
longestBounded : (Int -> List CArm -> Option CTree) ->
  Int ->
  List CArm ->
  (List CArm, List CArm)
longestBounded within dropped arms = grow (cutAfter 1) 2
  where
    cutAfter count =
      let (first, rest) = splitBodies count arms
      (map (rebaseAlt dropped) first, rest)
    grow (held@(_, [])) _ = held
    grow held count =
      let longer = cutAfter count
      if isSome (boundedTree within (fst longer)) then
        grow longer (count * 2)
      else
        held

-- [arms] cut before the body after the first [count].
splitBodies : Int -> List CArm -> (List CArm, List CArm)
splitBodies _ [] = ([], [])
splitBodies count (arm :: rest)
  | carmOwnsBody arm && count <= 0 = ([], arm :: rest)
  | otherwise =
    let left = if carmOwnsBody arm then count - 1 else count
    let (first, after) = splitBodies left rest
    (arm :: first, after)

carmOwnsBody : CArm -> Bool
carmOwnsBody (CArm _ _ _) = True
carmOwnsBody (CArmAlt _ _ _) = False

-- An arm of a list whose first [dropped] arms are gone.
rebaseAlt : Int -> CArm -> CArm
rebaseAlt dropped (CArmAlt pat guards owner) =
  CArmAlt pat guards (owner - dropped)
rebaseAlt _ (arm@(CArm _ _ _)) = arm

-- [use] over a scrutinee equal to [scrut] that is a variable or a tuple of them,
-- under the bindings that takes, evaluated in the order [scrut] evaluates them.
overScrutinee : CExpr -> (CExpr -> CExpr) -> CExpr
overScrutinee (CTuple es) use = overParts es 0 [] use
overScrutinee scrut use =
  overParts
    [scrut]
    0
    []
    (known => match known
      CTuple [only] => use only
      other => use other)

overParts : List CExpr -> Int -> List CExpr -> (CExpr -> CExpr) -> CExpr
overParts [] _ done use = use (CTuple (reverseL done))
overParts ((e@(CVar _ _)) :: rest) i done use =
  overParts rest (i + 1) (e :: done) use
overParts (e :: rest) i done use =
  let name = "$ms$\{intToString i}"
  CLet
    False
    (PVar name (Loc "" 0 0 0 0) noBinderId)
    e
    (overParts rest (i + 1) (CVar name AGlobal :: done) use)

-- A byte literal pattern is its `U8` word, like the expression `lower` gives the
-- same literal, so no matrix, decision tree or engine sees `LByte`.  A pattern
-- enters Core IR through `lowerOrClause` (clauses, impl methods), `lowerErasedClause`
-- (interface defaults), `orDefaultParams` (lambdas), `letDecision`/`CLet`, `lowerArm` or `lowerGuard`;
-- each of those erases through here, and a new entry must too.  The place of a
-- pattern (`PLoc`) ends here, so no later pass of the compiler sees one.
export
eraseBytePat : Pat -> Pat
eraseBytePat (PLit (LByte n)) = PLit (LInt n)
eraseBytePat (PCon c org ps) = PCon c org (map eraseBytePat ps)
eraseBytePat (PCons h t) = PCons (eraseBytePat h) (eraseBytePat t)
eraseBytePat (PTuple ps) = PTuple (map eraseBytePat ps)
eraseBytePat (PList ps) = PList (map eraseBytePat ps)
eraseBytePat (PLoc _ p) = eraseBytePat p
eraseBytePat (PAs x l bid p) = PAs x l bid (eraseBytePat p)
eraseBytePat (POr ps) = POr (map eraseBytePat ps)
eraseBytePat (PRng lo hi incl) = PRng (eraseByteLit lo) (eraseByteLit hi) incl
eraseBytePat (PRec n org fs open) = PRec n org (map eraseBytePatField fs) open
eraseBytePat (p@(PLit _ | PVar _ _ _ | PWild | PAnn _ _)) = p

eraseBytePatField : RecPatField -> RecPatField
eraseBytePatField (RecPatField n l bid sub) =
  RecPatField n l bid (map eraseBytePat sub)

eraseByteLit : Lit -> Lit
eraseByteLit (LByte n) = LInt n
eraseByteLit l = l

export
eraseByteGuard : Guard -> Guard
eraseByteGuard (GBind p e) = GBind (eraseBytePat p) e
eraseByteGuard g = g

-- ── arms that several leaves select ─────────────────────────────────────────

-- The arms, by index, whose body an emitter writes once and has each leaf branch to:
-- those a candidate names, and those that more than one leaf selects and whose body is
-- not small.  A copy at each leaf would multiply the body by its leaves, and a match
-- inside it once more.
export
sharedArms : List CArm -> CTree -> OrdMap Unit
sharedArms arms tree =
  let leaves = leafCounts tree omEmpty
  let note (acc, i) arm =
    let next = match arm
      CArmAlt _ _ owner => omInsert (intToString owner) () acc
      CArm pat guards body =>
        let count = optionOr 0 (omLookup (intToString i) leaves)
        if count > 1
          && isWorthSharing count body
          && listLen (patBinders pat ++ flatMap guardBinders guards)
            <= sharedBinderCap then
          omInsert (intToString i) () acc
        else
          acc
    (next, i + 1)
  fst (fold note (omEmpty, 0) arms)

-- How many leaves select each arm, by index.
leafCounts : CTree -> OrdMap Int -> OrdMap Int
leafCounts (CTFail _) acc = acc
leafCounts (CTLeaf i) acc = countLeaf i acc
leafCounts (CTGuard i t) acc = leafCounts t (countLeaf i acc)
leafCounts (CTDrop t) acc = leafCounts t acc
leafCounts (CTSwitch branches t) acc =
  leafCounts
    t
    (fold (acc2 (CTBranch _ sub) => leafCounts sub acc2) acc branches)

countLeaf : Int -> OrdMap Int -> OrdMap Int
countLeaf i acc =
  let key = intToString i
  omInsert key (1 + optionOr 0 (omLookup key acc)) acc

-- The most variables an arm shares its body under.  A leaf hands them all over, and a
-- Wasm block has at most 1,000 results.
sharedBinderCap : Int
sharedBinderCap = 100

-- Whether [count] copies of [body] take more than one copy and a branch from each
-- leaf.  A body of a few nodes is no larger than the branch, and a call or a constant
-- where it is needed runs a jump sooner.
isWorthSharing : Int -> CExpr -> Bool
isWorthSharing count body =
  let nodes = sharedCopyNodes - nodesLeft sharedCopyNodes body
  nodes >= sharedBodyNodes && nodes * (count - 1) >= sharedCopyNodes

sharedBodyNodes : Int
sharedBodyNodes = 8

sharedCopyNodes : Int
sharedCopyNodes = 32

-- What is left of [budget] after one for each node of [e]; the walk stops at none.
nodesLeft : Int -> CExpr -> Int
nodesLeft budget e =
  if budget <= 0 then 0 else foldKids nodesLeft (budget - 1) e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Arm" true) (mem "Expr" true) (mem "Guard" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "guardHasOr" false) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "orCandidates" false) (mem "patBoundNames" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CTBranch" true) (mem "CTree" true) (mem "FailSite" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldKids" false) (mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "reverseL" false))))
(DTypeSig true "armCandidates" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Guard")))))))
(DFunDef false "armCandidates" ((PVar "pat") (PVar "guards")) (EBlock (DoLet false false (PVar "guards'") (EApp (EVar "guardsOverValues") (EVar "guards"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "guards'")))) (EApp (EVar "orCandidates") (EVar "pat"))))))
(DTypeSig false "guardsOverValues" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyCon "Guard"))))
(DFunDef false "guardsOverValues" ((PList)) (EListLit))
(DFunDef false "guardsOverValues" ((PCons (PVar "g") (PVar "gs"))) (EMatch (EVar "g") (arm (PCon "GBind" (PVar "p") (PVar "e")) ((GBool (EApp (EVar "guardHasOr") (EVar "g")))) (EBlock (DoLet false false (PTuple (PVar "inside") (PVar "after")) (EIf (EApp (EVar "noneOverlap") (EApp (EVar "orCandidates") (EVar "p"))) (ETuple (EListLit) (EVar "gs")) (ETuple (EVar "gs") (EListLit)))) (DoLet false false (PVar "names") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "patBoundNames") (EVar "p")) (EApp (EApp (EVar "flatMap") (EVar "guardNames")) (EVar "inside")))) (EVar "omEmpty")))) (DoLet false false (PVar "value") (EIf (EApp (EApp (EVar "any") (EVar "guardHasOr")) (EVar "inside")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBoundNames") (EVar "p"))) (EVar "omEmpty")))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "ELam") (EListLit (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "PLit") (EVar "LUnit"))) (EVar "PTuple")) (EApp (EApp (EVar "map") (EVar "varPat")) (EVar "own"))))) (EApp (EApp (EVar "EMatch") (EApp (EVar "ELit") (EVar "LUnit"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "inside")) (EApp (EVar "foundOf") (EVar "names"))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "EListLit") (EListLit))))))) (DoLet false false (PVar "call") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "restVar"))) (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "ETuple")) (EApp (EApp (EVar "map") (EVar "EVar")) (EVar "own"))))) (DoExpr (EApp (EApp (EVar "GBind") (EApp (EVar "foundPat") (EVar "names"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EVar "varPat") (EVar "restVar"))) (EVar "rest")) (EApp (EApp (EVar "EMatch") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EListLit (EApp (EApp (EVar "GBind") (EApp (EVar "foundPat") (EVar "names"))) (EVar "call")))) (EApp (EVar "foundOf") (EVar "names"))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "EListLit") (EListLit))))))))) (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EApp (EVar "GBool") (EApp (EApp (EVar "EMatch") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "inside")) (EApp (EVar "ELit") (EApp (EVar "LBool") (EVar "True")))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "ELit") (EApp (EVar "LBool") (EVar "False"))))))) (EApp (EApp (EVar "GBind") (EApp (EVar "foundPat") (EVar "names"))) (EApp (EApp (EVar "EMatch") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "inside")) (EApp (EVar "foundOf") (EVar "names"))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "EListLit") (EListLit))))))))) (DoExpr (EBinOp "::" (EVar "value") (EApp (EVar "guardsOverValues") (EVar "after")))))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EBinOp "::" (EVar "g") (EApp (EVar "guardsOverValues") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "noneOverlap" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "noneOverlap" ((PList)) (EVar "True"))
(DFunDef false "noneOverlap" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "&&" (EApp (EApp (EVar "all") (EApp (EVar "apart") (EVar "p"))) (EVar "ps")) (EApp (EVar "noneOverlap") (EVar "ps"))))
(DTypeSig false "apart" (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "apart" ((PCon "PLoc" PWild (PVar "p")) (PVar "q")) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PVar "p") (PCon "PLoc" PWild (PVar "q"))) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PCon "PAs" PWild PWild PWild (PVar "p")) (PVar "q")) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PVar "p") (PCon "PAs" PWild PWild PWild (PVar "q"))) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PCon "PLit" (PVar "a")) (PCon "PLit" (PVar "b"))) (EApp (EApp (EVar "litsApart") (EVar "a")) (EVar "b")))
(DFunDef false "apart" ((PCon "PCon" (PVar "c") PWild (PVar "ps")) (PCon "PCon" (PVar "d") PWild (PVar "qs"))) (EBinOp "||" (EBinOp "/=" (EVar "c") (EVar "d")) (EApp (EApp (EVar "anyApart") (EVar "ps")) (EVar "qs"))))
(DFunDef false "apart" ((PCon "PTuple" (PVar "ps")) (PCon "PTuple" (PVar "qs"))) (EApp (EApp (EVar "anyApart") (EVar "ps")) (EVar "qs")))
(DFunDef false "apart" ((PCon "PCons" (PVar "p") (PVar "ps")) (PCon "PCons" (PVar "q") (PVar "qs"))) (EBinOp "||" (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")) (EApp (EApp (EVar "apart") (EVar "ps")) (EVar "qs"))))
(DFunDef false "apart" ((PCon "PCons" PWild PWild) (PCon "PList" (PList))) (EVar "True"))
(DFunDef false "apart" ((PCon "PList" (PList)) (PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "apart" ((PCon "PList" (PVar "ps")) (PCon "PList" (PVar "qs"))) (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "ps")) (EApp (EVar "listLen") (EVar "qs"))) (EApp (EApp (EVar "anyApart") (EVar "ps")) (EVar "qs"))))
(DFunDef false "apart" (PWild PWild) (EVar "False"))
(DTypeSig false "anyApart" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))
(DFunDef false "anyApart" ((PVar "ps") (PVar "qs")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "p") (PVar "q"))) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))) (EApp (EApp (EVar "zip") (EVar "ps")) (EVar "qs"))))
(DTypeSig false "litsApart" (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyCon "Bool"))))
(DFunDef false "litsApart" ((PCon "LInt" (PVar "a")) (PCon "LInt" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LByte" (PVar "a")) (PCon "LByte" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LString" (PVar "a")) (PCon "LString" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LChar" (PVar "a")) (PCon "LChar" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LBool" (PVar "a")) (PCon "LBool" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" (PWild PWild) (EVar "False"))
(DTypeSig false "guardNames" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardNames" ((PCon "GBind" (PVar "p") PWild)) (EApp (EVar "patBoundNames") (EVar "p")))
(DFunDef false "guardNames" ((PCon "GBool" PWild)) (EListLit))
(DTypeSig false "foundOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr")))
(DFunDef false "foundOf" ((PVar "names")) (EApp (EVar "EListLit") (EListLit (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "ETuple")) (EApp (EApp (EVar "map") (EVar "EVar")) (EVar "names"))))))
(DTypeSig false "foundPat" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Pat")))
(DFunDef false "foundPat" ((PVar "names")) (EApp (EVar "PList") (EListLit (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "PLit") (EVar "LUnit"))) (EVar "PTuple")) (EApp (EApp (EVar "map") (EVar "varPat")) (EVar "names"))))))
(DTypeSig false "varPat" (TyFun (TyCon "String") (TyCon "Pat")))
(DFunDef false "varPat" ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DTypeSig false "restVar" (TyCon "String"))
(DFunDef false "restVar" () (ELit (LString "$guards")))
(DTypeSig false "unitOrTuple" (TyFun (TyVar "a") (TyFun (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "unitOrTuple" ((PVar "unit") PWild (PList)) (EVar "unit"))
(DFunDef false "unitOrTuple" (PWild PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "unitOrTuple" (PWild (PVar "tuple") (PVar "xs")) (EApp (EVar "tuple") (EVar "xs")))
(DTypeSig true "withFailSite" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTFail" PWild)) (EApp (EVar "CTFail") (EVar "site")))
(DFunDef false "withFailSite" (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EVar "CTLeaf") (EVar "i")))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTGuard" (PVar "i") (PVar "t"))) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EVar "failSiteBranch") (EVar "site"))) (EVar "bs"))) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "d"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTDrop" (PVar "t"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig false "failSiteBranch" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "failSiteBranch" ((PVar "site") (PCon "CTBranch" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig true "treeFailSite" (TyFun (TyCon "CTree") (TyCon "FailSite")))
(DFunDef false "treeFailSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EApp (EVar "NoArm") (EVar "noDeclLoc")))))
(DTypeSig true "treeFailSiteOpt" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTFail" (PVar "s"))) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTLeaf" PWild)) (EVar "None"))
(DFunDef false "treeFailSiteOpt" ((PCon "CTGuard" PWild (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EMatch (EApp (EVar "firstBranchFailSite") (EVar "bs")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "treeFailSiteOpt") (EVar "d")))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DTypeSig false "firstBranchFailSite" (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "firstBranchFailSite" ((PList)) (EVar "None"))
(DFunDef false "firstBranchFailSite" ((PCons (PCon "CTBranch" PWild (PVar "t")) (PVar "rest"))) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "firstBranchFailSite") (EVar "rest")))))
(DTypeSig true "boundedDecision" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))
(DFunDef false "boundedDecision" ((PVar "within") (PVar "whole") (PVar "scrut") (PVar "arms")) (EMatch (EApp (EApp (EVar "boundedTree") (EVar "within")) (EVar "arms")) (arm (PCon "Some" (PVar "tree")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EVar "tree"))) (arm (PCon "None") () (EApp (EApp (EVar "overScrutinee") (EVar "scrut")) (ELam ((PVar "known")) (EApp (EApp (EApp (EApp (EVar "cutDecision") (EVar "within")) (EVar "whole")) (EVar "known")) (EVar "arms")))))))
(DTypeSig false "treeBound" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Int")))
(DFunDef false "treeBound" ((PVar "arms")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "arm")) (EBinOp "+" (EVar "acc") (EBinOp "*" (ELit (LInt 16)) (EApp (EVar "patSize") (EApp (EVar "carmPat") (EVar "arm"))))))) (ELit (LInt 256))) (EVar "arms")))
(DTypeSig false "patSize" (TyFun (TyCon "Pat") (TyCon "Int")))
(DFunDef false "patSize" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild"))) (ELit (LInt 1)))
(DFunDef false "patSize" ((POr (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit (LInt 1)))
(DFunDef false "patSize" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EBinOp "+" (EVar "acc") (EApp (EVar "patSize") (EVar "p"))))) (ELit (LInt 1))) (EVar "ps")))
(DFunDef false "patSize" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "patSize") (EVar "h"))) (EApp (EVar "patSize") (EVar "t"))))
(DFunDef false "patSize" ((POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EBinOp "+" (EVar "acc") (EApp (EVar "patSize") (EVar "p"))))) (ELit (LInt 1))) (EVar "ps")))
(DFunDef false "patSize" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patSize") (EVar "p")))
(DFunDef false "patSize" ((PCon "PRec" PWild PWild PWild PWild)) (ELit (LInt 1)))
(DFunDef false "patSize" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patSize") (EVar "p")))
(DTypeSig true "carmPat" (TyFun (TyCon "CArm") (TyCon "Pat")))
(DFunDef false "carmPat" ((PCon "CArm" (PVar "pat") PWild PWild)) (EVar "pat"))
(DFunDef false "carmPat" ((PCon "CArmAlt" (PVar "pat") PWild PWild)) (EVar "pat"))
(DTypeSig false "boundedTree" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))))
(DFunDef false "boundedTree" ((PVar "within") (PVar "arms")) (EApp (EApp (EVar "within") (EApp (EVar "treeBound") (EVar "arms"))) (EVar "arms")))
(DTypeSig false "cutDecision" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))
(DFunDef false "cutDecision" ((PVar "within") (PVar "whole") (PVar "known")) (ELetGroup ((lgb "go" (clause ((PVar "dropped") (PVar "arms")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "rest")) (EApp (EApp (EApp (EVar "longestBounded") (EVar "within")) (EVar "dropped")) (EVar "arms"))) (DoExpr (EMatch (EVar "rest") (arm (PList) () (EApp (EApp (EApp (EVar "CDecision") (EVar "known")) (EVar "first")) (EApp (EVar "whole") (EVar "first")))) (arm PWild () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "dropped") (EApp (EVar "listLen") (EVar "first")))) (EVar "rest"))) (DoLet false false (PVar "part") (EBinOp "++" (EVar "first") (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "PWild")) (EListLit)) (EVar "after"))))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "known")) (EVar "part")) (EApp (EVar "whole") (EVar "part")))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "longestBounded" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "CArm")))))))
(DFunDef false "longestBounded" ((PVar "within") (PVar "dropped") (PVar "arms")) (ELetGroup ((lgb "cutAfter" (clause ((PVar "count")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "rest")) (EApp (EApp (EVar "splitBodies") (EVar "count")) (EVar "arms"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EVar "rebaseAlt") (EVar "dropped"))) (EVar "first")) (EVar "rest")))))) (lgb "grow" (clause ((PAs "held" (PTuple PWild (PList))) PWild) (EVar "held")) (clause ((PVar "held") (PVar "count")) (EBlock (DoLet false false (PVar "longer") (EApp (EVar "cutAfter") (EVar "count"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundedTree") (EVar "within")) (EApp (EVar "fst") (EVar "longer")))) (EApp (EApp (EVar "grow") (EVar "longer")) (EBinOp "*" (EVar "count") (ELit (LInt 2)))) (EVar "held"))))))) (EApp (EApp (EVar "grow") (EApp (EVar "cutAfter") (ELit (LInt 1)))) (ELit (LInt 2)))))
(DTypeSig false "splitBodies" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "CArm"))))))
(DFunDef false "splitBodies" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitBodies" ((PVar "count") (PCons (PVar "arm") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "carmOwnsBody") (EVar "arm")) (EBinOp "<=" (EVar "count") (ELit (LInt 0)))) (ETuple (EListLit) (EBinOp "::" (EVar "arm") (EVar "rest"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "left") (EIf (EApp (EVar "carmOwnsBody") (EVar "arm")) (EBinOp "-" (EVar "count") (ELit (LInt 1))) (EVar "count"))) (DoLet false false (PTuple (PVar "first") (PVar "after")) (EApp (EApp (EVar "splitBodies") (EVar "left")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "arm") (EVar "first")) (EVar "after")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "carmOwnsBody" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "carmOwnsBody" ((PCon "CArm" PWild PWild PWild)) (EVar "True"))
(DFunDef false "carmOwnsBody" ((PCon "CArmAlt" PWild PWild PWild)) (EVar "False"))
(DTypeSig false "rebaseAlt" (TyFun (TyCon "Int") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "rebaseAlt" ((PVar "dropped") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards")) (EBinOp "-" (EVar "owner") (EVar "dropped"))))
(DFunDef false "rebaseAlt" (PWild (PAs "arm" (PCon "CArm" PWild PWild PWild))) (EVar "arm"))
(DTypeSig false "overScrutinee" (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "overScrutinee" ((PCon "CTuple" (PVar "es")) (PVar "use")) (EApp (EApp (EApp (EApp (EVar "overParts") (EVar "es")) (ELit (LInt 0))) (EListLit)) (EVar "use")))
(DFunDef false "overScrutinee" ((PVar "scrut") (PVar "use")) (EApp (EApp (EApp (EApp (EVar "overParts") (EListLit (EVar "scrut"))) (ELit (LInt 0))) (EListLit)) (ELam ((PVar "known")) (EMatch (EVar "known") (arm (PCon "CTuple" (PList (PVar "only"))) () (EApp (EVar "use") (EVar "only"))) (arm (PVar "other") () (EApp (EVar "use") (EVar "other")))))))
(DTypeSig false "overParts" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr"))))))
(DFunDef false "overParts" ((PList) PWild (PVar "done") (PVar "use")) (EApp (EVar "use") (EApp (EVar "CTuple") (EApp (EVar "reverseL") (EVar "done")))))
(DFunDef false "overParts" ((PCons (PAs "e" (PCon "CVar" PWild PWild)) (PVar "rest")) (PVar "i") (PVar "done") (PVar "use")) (EApp (EApp (EApp (EApp (EVar "overParts") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "e") (EVar "done"))) (EVar "use")))
(DFunDef false "overParts" ((PCons (PVar "e") (PVar "rest")) (PVar "i") (PVar "done") (PVar "use")) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "$ms$")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "overParts") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")) (EVar "done"))) (EVar "use"))))))
(DTypeSig true "eraseBytePat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "eraseBytePat" ((PCon "PLit" (PCon "LByte" (PVar "n")))) (EApp (EVar "PLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "eraseBytePat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EVar "eraseBytePat") (EVar "h"))) (EApp (EVar "eraseBytePat") (EVar "t"))))
(DFunDef false "eraseBytePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "eraseBytePat") (EVar "p")))
(DFunDef false "eraseBytePat" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "eraseBytePat") (EVar "p"))))
(DFunDef false "eraseBytePat" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EApp (EVar "eraseByteLit") (EVar "lo"))) (EApp (EVar "eraseByteLit") (EVar "hi"))) (EVar "incl")))
(DFunDef false "eraseBytePat" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "eraseBytePatField")) (EVar "fs"))) (EVar "open")))
(DFunDef false "eraseBytePat" ((PAs "p" (POr (PCon "PLit" PWild) (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "eraseBytePatField" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "eraseBytePatField" ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "sub"))))
(DTypeSig false "eraseByteLit" (TyFun (TyCon "Lit") (TyCon "Lit")))
(DFunDef false "eraseByteLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "LInt") (EVar "n")))
(DFunDef false "eraseByteLit" ((PVar "l")) (EVar "l"))
(DTypeSig true "eraseByteGuard" (TyFun (TyCon "Guard") (TyCon "Guard")))
(DFunDef false "eraseByteGuard" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EVar "e")))
(DFunDef false "eraseByteGuard" ((PVar "g")) (EVar "g"))
(DTypeSig true "sharedArms" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "sharedArms" ((PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "leaves") (EApp (EApp (EVar "leafCounts") (EVar "tree")) (EVar "omEmpty"))) (DoLet false true (PVar "note") (ELam ((PTuple (PVar "acc") (PVar "i"))) (ELam ((PVar "arm")) (EBlock (DoLet false false (PVar "next") (EMatch (EVar "arm") (arm (PCon "CArmAlt" PWild PWild (PVar "owner")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "owner"))) (ELit LUnit)) (EVar "acc"))) (arm (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) () (EBlock (DoLet false false (PVar "count") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EVar "leaves")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "count") (ELit (LInt 1))) (EApp (EApp (EVar "isWorthSharing") (EVar "count")) (EVar "body"))) (EBinOp "<=" (EApp (EVar "listLen") (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EVar "flatMap") (EVar "guardBinders")) (EVar "guards")))) (EVar "sharedBinderCap"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "acc")) (EVar "acc"))))))) (DoExpr (ETuple (EVar "next") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (DoExpr (EApp (EVar "fst") (EApp (EApp (EApp (EVar "fold") (EVar "note")) (ETuple (EVar "omEmpty") (ELit (LInt 0)))) (EVar "arms"))))))
(DTypeSig false "leafCounts" (TyFun (TyCon "CTree") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leafCounts" ((PCon "CTFail" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "leafCounts" ((PCon "CTLeaf" (PVar "i")) (PVar "acc")) (EApp (EApp (EVar "countLeaf") (EVar "i")) (EVar "acc")))
(DFunDef false "leafCounts" ((PCon "CTGuard" (PVar "i") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "leafCounts") (EVar "t")) (EApp (EApp (EVar "countLeaf") (EVar "i")) (EVar "acc"))))
(DFunDef false "leafCounts" ((PCon "CTDrop" (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "leafCounts") (EVar "t")) (EVar "acc")))
(DFunDef false "leafCounts" ((PCon "CTSwitch" (PVar "branches") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "leafCounts") (EVar "t")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PCon "CTBranch" PWild (PVar "sub"))) (EApp (EApp (EVar "leafCounts") (EVar "sub")) (EVar "acc2")))) (EVar "acc")) (EVar "branches"))))
(DTypeSig false "countLeaf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "countLeaf" ((PVar "i") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "i"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc")))))
(DTypeSig false "sharedBinderCap" (TyCon "Int"))
(DFunDef false "sharedBinderCap" () (ELit (LInt 100)))
(DTypeSig false "isWorthSharing" (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isWorthSharing" ((PVar "count") (PVar "body")) (EBlock (DoLet false false (PVar "nodes") (EBinOp "-" (EVar "sharedCopyNodes") (EApp (EApp (EVar "nodesLeft") (EVar "sharedCopyNodes")) (EVar "body")))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "nodes") (EVar "sharedBodyNodes")) (EBinOp ">=" (EBinOp "*" (EVar "nodes") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EVar "sharedCopyNodes"))))))
(DTypeSig false "sharedBodyNodes" (TyCon "Int"))
(DFunDef false "sharedBodyNodes" () (ELit (LInt 8)))
(DTypeSig false "sharedCopyNodes" (TyCon "Int"))
(DFunDef false "sharedCopyNodes" () (ELit (LInt 32)))
(DTypeSig false "nodesLeft" (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "nodesLeft" ((PVar "budget") (PVar "e")) (EIf (EBinOp "<=" (EVar "budget") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EApp (EVar "foldKids") (EVar "nodesLeft")) (EBinOp "-" (EVar "budget") (ELit (LInt 1)))) (EVar "e"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Arm" true) (mem "Expr" true) (mem "Guard" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "guardHasOr" false) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "orCandidates" false) (mem "patBoundNames" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CTBranch" true) (mem "CTree" true) (mem "FailSite" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldKids" false) (mem "guardBinders" false) (mem "patBinders" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "reverseL" false))))
(DTypeSig true "armCandidates" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Guard")))))))
(DFunDef false "armCandidates" ((PVar "pat") (PVar "guards")) (EBlock (DoLet false false (PVar "guards'") (EApp (EVar "guardsOverValues") (EVar "guards"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "guards'")))) (EApp (EVar "orCandidates") (EVar "pat"))))))
(DTypeSig false "guardsOverValues" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "List") (TyCon "Guard"))))
(DFunDef false "guardsOverValues" ((PList)) (EListLit))
(DFunDef false "guardsOverValues" ((PCons (PVar "g") (PVar "gs"))) (EMatch (EVar "g") (arm (PCon "GBind" (PVar "p") (PVar "e")) ((GBool (EApp (EVar "guardHasOr") (EVar "g")))) (EBlock (DoLet false false (PTuple (PVar "inside") (PVar "after")) (EIf (EApp (EVar "noneOverlap") (EApp (EVar "orCandidates") (EVar "p"))) (ETuple (EListLit) (EVar "gs")) (ETuple (EVar "gs") (EListLit)))) (DoLet false false (PVar "names") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "patBoundNames") (EVar "p")) (EApp (EApp (EDictApp "flatMap") (EVar "guardNames")) (EVar "inside")))) (EVar "omEmpty")))) (DoLet false false (PVar "value") (EIf (EApp (EApp (EDictApp "any") (EVar "guardHasOr")) (EVar "inside")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EVar "patBoundNames") (EVar "p"))) (EVar "omEmpty")))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "ELam") (EListLit (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "PLit") (EVar "LUnit"))) (EVar "PTuple")) (EApp (EApp (EMethodRef "map") (EVar "varPat")) (EVar "own"))))) (EApp (EApp (EVar "EMatch") (EApp (EVar "ELit") (EVar "LUnit"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "inside")) (EApp (EVar "foundOf") (EVar "names"))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "EListLit") (EListLit))))))) (DoLet false false (PVar "call") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "restVar"))) (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "ETuple")) (EApp (EApp (EMethodRef "map") (EVar "EVar")) (EVar "own"))))) (DoExpr (EApp (EApp (EVar "GBind") (EApp (EVar "foundPat") (EVar "names"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "noDeclLoc")) (EVar "False")) (EApp (EVar "varPat") (EVar "restVar"))) (EVar "rest")) (EApp (EApp (EVar "EMatch") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EListLit (EApp (EApp (EVar "GBind") (EApp (EVar "foundPat") (EVar "names"))) (EVar "call")))) (EApp (EVar "foundOf") (EVar "names"))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "EListLit") (EListLit))))))))) (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EApp (EVar "GBool") (EApp (EApp (EVar "EMatch") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "inside")) (EApp (EVar "ELit") (EApp (EVar "LBool") (EVar "True")))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "ELit") (EApp (EVar "LBool") (EVar "False"))))))) (EApp (EApp (EVar "GBind") (EApp (EVar "foundPat") (EVar "names"))) (EApp (EApp (EVar "EMatch") (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "inside")) (EApp (EVar "foundOf") (EVar "names"))) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EListLit)) (EApp (EVar "EListLit") (EListLit))))))))) (DoExpr (EBinOp "::" (EVar "value") (EApp (EVar "guardsOverValues") (EVar "after")))))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EBinOp "::" (EVar "g") (EApp (EVar "guardsOverValues") (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "noneOverlap" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "noneOverlap" ((PList)) (EVar "True"))
(DFunDef false "noneOverlap" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "&&" (EApp (EApp (EDictApp "all") (EApp (EVar "apart") (EVar "p"))) (EVar "ps")) (EApp (EVar "noneOverlap") (EVar "ps"))))
(DTypeSig false "apart" (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "apart" ((PCon "PLoc" PWild (PVar "p")) (PVar "q")) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PVar "p") (PCon "PLoc" PWild (PVar "q"))) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PCon "PAs" PWild PWild PWild (PVar "p")) (PVar "q")) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PVar "p") (PCon "PAs" PWild PWild PWild (PVar "q"))) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))
(DFunDef false "apart" ((PCon "PLit" (PVar "a")) (PCon "PLit" (PVar "b"))) (EApp (EApp (EVar "litsApart") (EVar "a")) (EVar "b")))
(DFunDef false "apart" ((PCon "PCon" (PVar "c") PWild (PVar "ps")) (PCon "PCon" (PVar "d") PWild (PVar "qs"))) (EBinOp "||" (EBinOp "/=" (EVar "c") (EVar "d")) (EApp (EApp (EVar "anyApart") (EVar "ps")) (EVar "qs"))))
(DFunDef false "apart" ((PCon "PTuple" (PVar "ps")) (PCon "PTuple" (PVar "qs"))) (EApp (EApp (EVar "anyApart") (EVar "ps")) (EVar "qs")))
(DFunDef false "apart" ((PCon "PCons" (PVar "p") (PVar "ps")) (PCon "PCons" (PVar "q") (PVar "qs"))) (EBinOp "||" (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")) (EApp (EApp (EVar "apart") (EVar "ps")) (EVar "qs"))))
(DFunDef false "apart" ((PCon "PCons" PWild PWild) (PCon "PList" (PList))) (EVar "True"))
(DFunDef false "apart" ((PCon "PList" (PList)) (PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "apart" ((PCon "PList" (PVar "ps")) (PCon "PList" (PVar "qs"))) (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "ps")) (EApp (EVar "listLen") (EVar "qs"))) (EApp (EApp (EVar "anyApart") (EVar "ps")) (EVar "qs"))))
(DFunDef false "apart" (PWild PWild) (EVar "False"))
(DTypeSig false "anyApart" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool"))))
(DFunDef false "anyApart" ((PVar "ps") (PVar "qs")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "p") (PVar "q"))) (EApp (EApp (EVar "apart") (EVar "p")) (EVar "q")))) (EApp (EApp (EVar "zip") (EVar "ps")) (EVar "qs"))))
(DTypeSig false "litsApart" (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyCon "Bool"))))
(DFunDef false "litsApart" ((PCon "LInt" (PVar "a")) (PCon "LInt" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LByte" (PVar "a")) (PCon "LByte" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LString" (PVar "a")) (PCon "LString" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LChar" (PVar "a")) (PCon "LChar" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" ((PCon "LBool" (PVar "a")) (PCon "LBool" (PVar "b"))) (EBinOp "/=" (EVar "a") (EVar "b")))
(DFunDef false "litsApart" (PWild PWild) (EVar "False"))
(DTypeSig false "guardNames" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardNames" ((PCon "GBind" (PVar "p") PWild)) (EApp (EVar "patBoundNames") (EVar "p")))
(DFunDef false "guardNames" ((PCon "GBool" PWild)) (EListLit))
(DTypeSig false "foundOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expr")))
(DFunDef false "foundOf" ((PVar "names")) (EApp (EVar "EListLit") (EListLit (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "ETuple")) (EApp (EApp (EMethodRef "map") (EVar "EVar")) (EVar "names"))))))
(DTypeSig false "foundPat" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Pat")))
(DFunDef false "foundPat" ((PVar "names")) (EApp (EVar "PList") (EListLit (EApp (EApp (EApp (EVar "unitOrTuple") (EApp (EVar "PLit") (EVar "LUnit"))) (EVar "PTuple")) (EApp (EApp (EMethodRef "map") (EVar "varPat")) (EVar "names"))))))
(DTypeSig false "varPat" (TyFun (TyCon "String") (TyCon "Pat")))
(DFunDef false "varPat" ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DTypeSig false "restVar" (TyCon "String"))
(DFunDef false "restVar" () (ELit (LString "$guards")))
(DTypeSig false "unitOrTuple" (TyFun (TyVar "a") (TyFun (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "unitOrTuple" ((PVar "unit") PWild (PList)) (EVar "unit"))
(DFunDef false "unitOrTuple" (PWild PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "unitOrTuple" (PWild (PVar "tuple") (PVar "xs")) (EApp (EVar "tuple") (EVar "xs")))
(DTypeSig true "withFailSite" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTFail" PWild)) (EApp (EVar "CTFail") (EVar "site")))
(DFunDef false "withFailSite" (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EVar "CTLeaf") (EVar "i")))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTGuard" (PVar "i") (PVar "t"))) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EVar "failSiteBranch") (EVar "site"))) (EVar "bs"))) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "d"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTDrop" (PVar "t"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig false "failSiteBranch" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "failSiteBranch" ((PVar "site") (PCon "CTBranch" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig true "treeFailSite" (TyFun (TyCon "CTree") (TyCon "FailSite")))
(DFunDef false "treeFailSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EApp (EVar "NoArm") (EVar "noDeclLoc")))))
(DTypeSig true "treeFailSiteOpt" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTFail" (PVar "s"))) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTLeaf" PWild)) (EVar "None"))
(DFunDef false "treeFailSiteOpt" ((PCon "CTGuard" PWild (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EMatch (EApp (EVar "firstBranchFailSite") (EVar "bs")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "treeFailSiteOpt") (EVar "d")))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DTypeSig false "firstBranchFailSite" (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "firstBranchFailSite" ((PList)) (EVar "None"))
(DFunDef false "firstBranchFailSite" ((PCons (PCon "CTBranch" PWild (PVar "t")) (PVar "rest"))) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "firstBranchFailSite") (EVar "rest")))))
(DTypeSig true "boundedDecision" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))
(DFunDef false "boundedDecision" ((PVar "within") (PVar "whole") (PVar "scrut") (PVar "arms")) (EMatch (EApp (EApp (EVar "boundedTree") (EVar "within")) (EVar "arms")) (arm (PCon "Some" (PVar "tree")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EVar "tree"))) (arm (PCon "None") () (EApp (EApp (EVar "overScrutinee") (EVar "scrut")) (ELam ((PVar "known")) (EApp (EApp (EApp (EApp (EVar "cutDecision") (EVar "within")) (EVar "whole")) (EVar "known")) (EVar "arms")))))))
(DTypeSig false "treeBound" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Int")))
(DFunDef false "treeBound" ((PVar "arms")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "arm")) (EBinOp "+" (EVar "acc") (EBinOp "*" (ELit (LInt 16)) (EApp (EVar "patSize") (EApp (EVar "carmPat") (EVar "arm"))))))) (ELit (LInt 256))) (EVar "arms")))
(DTypeSig false "patSize" (TyFun (TyCon "Pat") (TyCon "Int")))
(DFunDef false "patSize" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild"))) (ELit (LInt 1)))
(DFunDef false "patSize" ((POr (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit (LInt 1)))
(DFunDef false "patSize" ((PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EBinOp "+" (EVar "acc") (EApp (EVar "patSize") (EVar "p"))))) (ELit (LInt 1))) (EVar "ps")))
(DFunDef false "patSize" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "patSize") (EVar "h"))) (EApp (EVar "patSize") (EVar "t"))))
(DFunDef false "patSize" ((POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EBinOp "+" (EVar "acc") (EApp (EVar "patSize") (EVar "p"))))) (ELit (LInt 1))) (EVar "ps")))
(DFunDef false "patSize" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patSize") (EVar "p")))
(DFunDef false "patSize" ((PCon "PRec" PWild PWild PWild PWild)) (ELit (LInt 1)))
(DFunDef false "patSize" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patSize") (EVar "p")))
(DTypeSig true "carmPat" (TyFun (TyCon "CArm") (TyCon "Pat")))
(DFunDef false "carmPat" ((PCon "CArm" (PVar "pat") PWild PWild)) (EVar "pat"))
(DFunDef false "carmPat" ((PCon "CArmAlt" (PVar "pat") PWild PWild)) (EVar "pat"))
(DTypeSig false "boundedTree" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))))
(DFunDef false "boundedTree" ((PVar "within") (PVar "arms")) (EApp (EApp (EVar "within") (EApp (EVar "treeBound") (EVar "arms"))) (EVar "arms")))
(DTypeSig false "cutDecision" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))
(DFunDef false "cutDecision" ((PVar "within") (PVar "whole") (PVar "known")) (ELetGroup ((lgb "go" (clause ((PVar "dropped") (PVar "arms")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "rest")) (EApp (EApp (EApp (EVar "longestBounded") (EVar "within")) (EVar "dropped")) (EVar "arms"))) (DoExpr (EMatch (EVar "rest") (arm (PList) () (EApp (EApp (EApp (EVar "CDecision") (EVar "known")) (EVar "first")) (EApp (EVar "whole") (EVar "first")))) (arm PWild () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "dropped") (EApp (EVar "listLen") (EVar "first")))) (EVar "rest"))) (DoLet false false (PVar "part") (EBinOp "++" (EVar "first") (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "PWild")) (EListLit)) (EVar "after"))))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "known")) (EVar "part")) (EApp (EVar "whole") (EVar "part")))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "longestBounded" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "CArm")))))))
(DFunDef false "longestBounded" ((PVar "within") (PVar "dropped") (PVar "arms")) (ELetGroup ((lgb "cutAfter" (clause ((PVar "count")) (EBlock (DoLet false false (PTuple (PVar "first") (PVar "rest")) (EApp (EApp (EVar "splitBodies") (EDictApp "count")) (EVar "arms"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EVar "rebaseAlt") (EVar "dropped"))) (EVar "first")) (EVar "rest")))))) (lgb "grow" (clause ((PAs "held" (PTuple PWild (PList))) PWild) (EVar "held")) (clause ((PVar "held") (PVar "count")) (EBlock (DoLet false false (PVar "longer") (EApp (EVar "cutAfter") (EDictApp "count"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundedTree") (EVar "within")) (EApp (EVar "fst") (EVar "longer")))) (EApp (EApp (EVar "grow") (EVar "longer")) (EBinOp "*" (EDictApp "count") (ELit (LInt 2)))) (EVar "held"))))))) (EApp (EApp (EVar "grow") (EApp (EVar "cutAfter") (ELit (LInt 1)))) (ELit (LInt 2)))))
(DTypeSig false "splitBodies" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "CArm"))))))
(DFunDef false "splitBodies" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitBodies" ((PVar "count") (PCons (PVar "arm") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "carmOwnsBody") (EVar "arm")) (EBinOp "<=" (EDictApp "count") (ELit (LInt 0)))) (ETuple (EListLit) (EBinOp "::" (EVar "arm") (EVar "rest"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "left") (EIf (EApp (EVar "carmOwnsBody") (EVar "arm")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1))) (EDictApp "count"))) (DoLet false false (PTuple (PVar "first") (PVar "after")) (EApp (EApp (EVar "splitBodies") (EVar "left")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "arm") (EVar "first")) (EVar "after")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "carmOwnsBody" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "carmOwnsBody" ((PCon "CArm" PWild PWild PWild)) (EVar "True"))
(DFunDef false "carmOwnsBody" ((PCon "CArmAlt" PWild PWild PWild)) (EVar "False"))
(DTypeSig false "rebaseAlt" (TyFun (TyCon "Int") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "rebaseAlt" ((PVar "dropped") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards")) (EBinOp "-" (EVar "owner") (EVar "dropped"))))
(DFunDef false "rebaseAlt" (PWild (PAs "arm" (PCon "CArm" PWild PWild PWild))) (EVar "arm"))
(DTypeSig false "overScrutinee" (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "overScrutinee" ((PCon "CTuple" (PVar "es")) (PVar "use")) (EApp (EApp (EApp (EApp (EVar "overParts") (EVar "es")) (ELit (LInt 0))) (EListLit)) (EVar "use")))
(DFunDef false "overScrutinee" ((PVar "scrut") (PVar "use")) (EApp (EApp (EApp (EApp (EVar "overParts") (EListLit (EVar "scrut"))) (ELit (LInt 0))) (EListLit)) (ELam ((PVar "known")) (EMatch (EVar "known") (arm (PCon "CTuple" (PList (PVar "only"))) () (EApp (EVar "use") (EVar "only"))) (arm (PVar "other") () (EApp (EVar "use") (EVar "other")))))))
(DTypeSig false "overParts" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr"))))))
(DFunDef false "overParts" ((PList) PWild (PVar "done") (PVar "use")) (EApp (EVar "use") (EApp (EVar "CTuple") (EApp (EVar "reverseL") (EVar "done")))))
(DFunDef false "overParts" ((PCons (PAs "e" (PCon "CVar" PWild PWild)) (PVar "rest")) (PVar "i") (PVar "done") (PVar "use")) (EApp (EApp (EApp (EApp (EVar "overParts") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "e") (EVar "done"))) (EVar "use")))
(DFunDef false "overParts" ((PCons (PVar "e") (PVar "rest")) (PVar "i") (PVar "done") (PVar "use")) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "$ms$")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "overParts") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")) (EVar "done"))) (EVar "use"))))))
(DTypeSig true "eraseBytePat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "eraseBytePat" ((PCon "PLit" (PCon "LByte" (PVar "n")))) (EApp (EVar "PLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "eraseBytePat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EVar "eraseBytePat") (EVar "h"))) (EApp (EVar "eraseBytePat") (EVar "t"))))
(DFunDef false "eraseBytePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "eraseBytePat") (EVar "p")))
(DFunDef false "eraseBytePat" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "eraseBytePat") (EVar "p"))))
(DFunDef false "eraseBytePat" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EApp (EVar "eraseByteLit") (EVar "lo"))) (EApp (EVar "eraseByteLit") (EVar "hi"))) (EVar "incl")))
(DFunDef false "eraseBytePat" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePatField")) (EVar "fs"))) (EVar "open")))
(DFunDef false "eraseBytePat" ((PAs "p" (POr (PCon "PLit" PWild) (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "eraseBytePatField" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "eraseBytePatField" ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EMethodRef "sub"))))
(DTypeSig false "eraseByteLit" (TyFun (TyCon "Lit") (TyCon "Lit")))
(DFunDef false "eraseByteLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "LInt") (EVar "n")))
(DFunDef false "eraseByteLit" ((PVar "l")) (EVar "l"))
(DTypeSig true "eraseByteGuard" (TyFun (TyCon "Guard") (TyCon "Guard")))
(DFunDef false "eraseByteGuard" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EVar "e")))
(DFunDef false "eraseByteGuard" ((PVar "g")) (EVar "g"))
(DTypeSig true "sharedArms" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "sharedArms" ((PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "leaves") (EApp (EApp (EVar "leafCounts") (EVar "tree")) (EVar "omEmpty"))) (DoLet false true (PVar "note") (ELam ((PTuple (PVar "acc") (PVar "i"))) (ELam ((PVar "arm")) (EBlock (DoLet false false (PVar "next") (EMatch (EVar "arm") (arm (PCon "CArmAlt" PWild PWild (PVar "owner")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "owner"))) (ELit LUnit)) (EVar "acc"))) (arm (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) () (EBlock (DoLet false false (PVar "count") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EVar "leaves")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EDictApp "count") (ELit (LInt 1))) (EApp (EApp (EVar "isWorthSharing") (EDictApp "count")) (EVar "body"))) (EBinOp "<=" (EApp (EVar "listLen") (EBinOp "++" (EApp (EVar "patBinders") (EVar "pat")) (EApp (EApp (EDictApp "flatMap") (EVar "guardBinders")) (EVar "guards")))) (EVar "sharedBinderCap"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "acc")) (EVar "acc"))))))) (DoExpr (ETuple (EVar "next") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (DoExpr (EApp (EVar "fst") (EApp (EApp (EApp (EMethodRef "fold") (EVar "note")) (ETuple (EVar "omEmpty") (ELit (LInt 0)))) (EVar "arms"))))))
(DTypeSig false "leafCounts" (TyFun (TyCon "CTree") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leafCounts" ((PCon "CTFail" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "leafCounts" ((PCon "CTLeaf" (PVar "i")) (PVar "acc")) (EApp (EApp (EVar "countLeaf") (EVar "i")) (EVar "acc")))
(DFunDef false "leafCounts" ((PCon "CTGuard" (PVar "i") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "leafCounts") (EVar "t")) (EApp (EApp (EVar "countLeaf") (EVar "i")) (EVar "acc"))))
(DFunDef false "leafCounts" ((PCon "CTDrop" (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "leafCounts") (EVar "t")) (EVar "acc")))
(DFunDef false "leafCounts" ((PCon "CTSwitch" (PVar "branches") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "leafCounts") (EVar "t")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PCon "CTBranch" PWild (PVar "sub"))) (EApp (EApp (EVar "leafCounts") (EMethodRef "sub")) (EVar "acc2")))) (EVar "acc")) (EVar "branches"))))
(DTypeSig false "countLeaf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "countLeaf" ((PVar "i") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "i"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc")))))
(DTypeSig false "sharedBinderCap" (TyCon "Int"))
(DFunDef false "sharedBinderCap" () (ELit (LInt 100)))
(DTypeSig false "isWorthSharing" (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isWorthSharing" ((PVar "count") (PVar "body")) (EBlock (DoLet false false (PVar "nodes") (EBinOp "-" (EVar "sharedCopyNodes") (EApp (EApp (EVar "nodesLeft") (EVar "sharedCopyNodes")) (EVar "body")))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "nodes") (EVar "sharedBodyNodes")) (EBinOp ">=" (EBinOp "*" (EVar "nodes") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EVar "sharedCopyNodes"))))))
(DTypeSig false "sharedBodyNodes" (TyCon "Int"))
(DFunDef false "sharedBodyNodes" () (ELit (LInt 8)))
(DTypeSig false "sharedCopyNodes" (TyCon "Int"))
(DFunDef false "sharedCopyNodes" () (ELit (LInt 32)))
(DTypeSig false "nodesLeft" (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "nodesLeft" ((PVar "budget") (PVar "e")) (EIf (EBinOp "<=" (EVar "budget") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EApp (EVar "foldKids") (EVar "nodesLeft")) (EBinOp "-" (EVar "budget") (ELit (LInt 1)))) (EVar "e"))))
