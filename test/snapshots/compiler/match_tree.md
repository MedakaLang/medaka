# META
source_lines=482
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/match_tree.mdk - the compilation of a match's arms into a decision
-- tree, by the column and constructor buckets of its pattern matrix.

import ir.match_decision.{
  boundedDecision, carmPat, eraseByteGuard, eraseBytePat, withFailSite
}
import frontend.ast.{
  isWildPat, Lit(..), noDeclLoc, Pat(..), Arm(..), TyConOrigin(..),
  guardMissName
}
import ir.core_ir.{
  CExpr(..), CArm(..), CTree(..), CTBranch(..), CHead(..), FailSite(..)
}
import list.{replicate}
import support.ordmap.{OrdMap, omEmpty, omInsert, omHasKey, omLookup}
import support.util.{listLen, allList, anyList, isNonEmptyL, reverseL}

export
armTreeable : Arm -> Bool
armTreeable (Arm pat _ _) = treeablePat pat

-- a pattern is tree-able if it is built only from constructors / lists / tuples
-- / literals / vars / wildcards / as-patterns / record / range patterns.
-- PRng and PRec canonicalize to PWild in the matrix (see canonPat); arms
-- containing them are marked as "needs guard" (patNeedsGuard) so the tree
-- emits CTGuard leaves that fall through on matchPat failure, preserving the
-- ordered semantics exactly.
treeablePat : Pat -> Bool
treeablePat PWild = True
treeablePat (PVar _ _ _) = True
treeablePat (PLit _) = True
treeablePat (PCon _ _ args) = allList treeablePat args
treeablePat (PCons h t) = treeablePat h && treeablePat t
treeablePat (PList ps) = allList treeablePat ps
treeablePat (PTuple ps) = allList treeablePat ps
treeablePat (PAs _ _ _ p) = treeablePat p
treeablePat (PRng _ _ _) = True
treeablePat (PRec _ _ _ _) = True
treeablePat (POr ps) = allList treeablePat ps
treeablePat (PAnn _ _) = False
treeablePat (PLoc _ p) = treeablePat p

-- Whether a leaf that selects this pattern must test it again: the matrix saw a
-- wildcard where the pattern can still miss.
export
patNeedsGuard : Pat -> Bool
patNeedsGuard (PRng _ _ _) = True
patNeedsGuard (PRec _ _ _ _) = True
patNeedsGuard (PCon _ _ args) = anyList patNeedsGuard args
patNeedsGuard (PCons h t) = patNeedsGuard h || patNeedsGuard t
patNeedsGuard (PList ps) = anyList patNeedsGuard ps
patNeedsGuard (PTuple ps) = anyList patNeedsGuard ps
patNeedsGuard (PAs _ _ _ p | PLoc _ p) = patNeedsGuard p
patNeedsGuard (POr _) = True
patNeedsGuard (PVar _ _ _ | PWild | PLit _ | PAnn _ _) = False

-- ── the tree of a pattern matrix ──────────────────────────────────────────
-- Discriminates the leftmost column and recurses on the rows each head keeps
-- (Maranget).  A row carries its arm's index, so a leaf knows the arm it selects.
-- [guarded] says of each arm, by index, whether it has a guard; it becomes a set
-- (`guardSet`) once, since every leaf asks it.  Every miss leaf raises [site].
export
compileTree : FailSite -> List Bool -> List (List Pat, Int) -> CTree
compileTree site guards rows =
  optionOr (CTFail site) (compileTreeWithin None site guards rows)

-- `compileTree`, or None when the tree takes more nodes than [bound] allows.
compileTreeWithin : Option Int ->
  FailSite ->
  List Bool ->
  List (List Pat, Int) ->
  Option CTree
compileTreeWithin bound site guards rows =
  let spare = Ref (optionOr maxTreeNodes bound)
  let tree = compileTreeG spare (guardSet 0 guards omEmpty) rows
  if !spare < 0 && isSome bound then None else Some (withFailSite site tree)

-- No tree a machine can hold has as many nodes.
maxTreeNodes : Int
maxTreeNodes = 4611686018427387903

-- Guarded ARM INDICES as an `OrdMap Unit` membership set: O(log N) per leaf
-- lookup where the `List Bool` walk was O(arm index).  Built once per
-- `compileTree` entry (twice per match at most — see `compileArmsC`), never
-- inside the recursion.  `nthBool guards i` was `False` for any `i` past the
-- list's end, so an index absent from the set reads exactly as it did.
guardSet : Int -> List Bool -> OrdMap Unit -> OrdMap Unit
guardSet _ [] acc = acc
guardSet i (True :: rest) acc =
  guardSet (i + 1) rest (omInsert (intToString i) () acc)
guardSet i (False :: rest) acc = guardSet (i + 1) rest acc

-- [spare] is how many nodes may still be made; once it is below zero the tree
-- is given up, and what is returned stands for nothing.
compileTreeG : Ref Int -> OrdMap Unit -> List (List Pat, Int) -> CTree
compileTreeG _ _ [] = CTFail (NoArm noDeclLoc)
compileTreeG spare guards (row :: rest) =
  if !spare < 0 then
    givenUp
  else
    spare := !spare - 1
    compileRows spare guards row rest (row :: rest)

givenUp : CTree
givenUp = CTFail (NoArm noDeclLoc)

compileRows : Ref Int ->
  OrdMap Unit ->
  (List Pat, Int) ->
  List (List Pat, Int) ->
  List (List Pat, Int) ->
  CTree
compileRows spare guards (pats, i) rest rows
  | allWild pats = leafOrGuard spare guards i rest
  | anyList rowHasCon rows = buildConSwitch spare guards rows
  | anyList rowHasLit rows = buildLitSwitch spare guards rows
  | otherwise = CTDrop (compileTreeG spare guards (map dropHead rows))

-- the first (highest-priority still-viable) row matches everything reaching
-- here: a guarded clause becomes a CTGuard whose failure resumes at `rest`; an
-- unguarded one terminates (later rows are unreachable, exactly as ordered).
leafOrGuard : Ref Int -> OrdMap Unit -> Int -> List (List Pat, Int) -> CTree
leafOrGuard spare guards i rest
  | omHasKey (intToString i) guards = CTGuard i (compileTreeG spare guards rest)
  | otherwise = CTLeaf i

-- #408: the switch's rows are bucketed by head in ONE pass and each branch is
-- handed its OWN rows, rather than every branch re-filtering the whole matrix.
-- Calling `specializeCon c a rows` once per distinct head instead has each
-- of those calls scan all N rows — O(N²) for an N-arm match over an N-ctor
-- type.  That cost is pure instruction count (each miss is an alloc-free
-- `c2 == c`), so it is invisible to both the op arm and the alloc arm of
-- perf_scaling and only surfaced once diff_compiler_stage_ir_scaling.sh graded
-- per-stage Callgrind Ir.  See `conBuckets` for the wildcard/ordering argument.
buildConSwitch : Ref Int -> OrdMap Unit -> List (List Pat, Int) -> CTree
buildConSwitch spare guards rows =
  let buckets = conBuckets 0 rows omEmpty
  let wilds = wildTailRows 0 rows
  CTSwitch
    (map (conBranch spare guards buckets wilds) (distinctConHeads rows))
    (compileTreeG spare guards (defaultMatrix rows))

-- Every wildcard row is in every branch, so a tree that is given up makes no more
-- branches: their rows alone would be quadratic in the arms.
conBranch : Ref Int ->
  OrdMap Unit ->
  OrdMap (List (Int, (List Pat, Int))) ->
  List (Int, (List Pat, Int)) ->
  (String, Int) ->
  CTBranch
conBranch spare guards buckets wilds (c, a)
  | !spare < 0 = CTBranch (decodeHead c a) givenUp
  | otherwise =
    CTBranch
      (decodeHead c a)
      (compileTreeG
        spare
        guards
        (mergeByOrd
          (reverseL (bucketRows c buckets))
          (map (padWildRow a) wilds)))

buildLitSwitch : Ref Int -> OrdMap Unit -> List (List Pat, Int) -> CTree
buildLitSwitch spare guards rows =
  let buckets = litBuckets 0 rows omEmpty
  let wilds = wildTailRows 0 rows
  CTSwitch
    (map (litBranch spare guards buckets wilds) (distinctLits rows))
    (compileTreeG spare guards (defaultMatrix rows))

-- Literal heads have arity 0, so a wildcard row contributes its tail unpadded —
-- exactly what the old `specLitRow _ (PWild::rest, i) = Some (rest, i)` did.
litBranch : Ref Int ->
  OrdMap Unit ->
  OrdMap (List (Int, (List Pat, Int))) ->
  List (Int, (List Pat, Int)) ->
  Lit ->
  CTBranch
litBranch spare guards buckets wilds l
  | !spare < 0 = CTBranch (HLit l) givenUp
  | otherwise =
    CTBranch
      (HLit l)
      (compileTreeG
        spare
        guards
        (mergeByOrd (reverseL (bucketRows (litKey l) buckets)) wilds))

-- map a canonical constructor name + arity to the runtime head the evaluator
-- tests with (the synthetic list/tuple/unit names canonPat introduced map back
-- to their real Value shapes; everything else is a plain named constructor).
-- The built-in forms key off RESERVED synthetic names (`__cons__`/`__nil__`/
-- `__unit__`/`__tuple__`, all un-writable as user ctors) — NOT the user-facing
-- `Cons`/`Nil`/`Unit`. A user `data T = Cons … | Nil` therefore lowers its
-- ctors to `HCon "Cons"`/`HCon "Nil"` (→ VCon shapes), not the built-in list
-- heads; aliasing the two was a silent ceval miscompile (decodeHead bug).
decodeHead : String -> Int -> CHead
decodeHead "__cons__" _ = HCons
decodeHead "__nil__" _ = HNil
decodeHead "__unit__" _ = HUnit
decodeHead "__tuple__" a = HTuple a
decodeHead c a = HCon c a

-- ── canonical patterns for the matrix (mirror exhaust.mdk's desugarPat) ─────
-- Var → wildcard; lists → reserved __cons__/__nil__ chains; tuples → __tuple__;
-- Unit literal → reserved __unit__; Bool literals → True/False nullary ctors —
-- so specialization is uniform. The list/unit forms use RESERVED synthetic names
-- (not the user-facing `Cons`/`Nil`/`Unit`) so a user ctor of the same name can't
-- alias the built-in head. Only tree-able patterns reach here (PRng/PRec gated).
tupleName : String
tupleName = "__tuple__"

-- reserved synthetic head names for the built-in list/unit forms. Like
-- `tupleName`, these are un-writable as user constructors (lower-case + leading
-- `__`), so a user ctor literally named `Cons`/`Nil`/`Unit` keeps its own name
-- through the matrix and lowers to `HCon`, never the built-in list/unit heads.
consName : String
consName = "__cons__"

nilName : String
nilName = "__nil__"

unitName : String
unitName = "__unit__"

-- The variable of a guard's miss arm binds nothing the body reads.
export
eraseMissPat : Arm -> Arm
eraseMissPat (arm@(Arm (PVar name _ _) guards body)) =
  if name == guardMissName then Arm PWild guards body else arm
eraseMissPat arm = arm

export
eraseByteArm : Arm -> Arm
eraseByteArm (Arm pat guards body) =
  Arm (eraseBytePat pat) (map eraseByteGuard guards) body

-- exported for the LLVM backend (slice 7): impl-method clauses are canonicalised
-- into the matrix form before `compileTree` (same as `cInitialRows` does for match
-- arms) — part of the shared backend-neutral decision-tree pass (Axis-1).
export
canonPat : Pat -> Pat
canonPat (PVar _ _ _) = PWild
canonPat PWild = PWild
canonPat (PLit (LBool True)) = PCon "True" OriginBuiltin []
canonPat (PLit (LBool False)) = PCon "False" OriginBuiltin []
canonPat (PLit LUnit) = PCon unitName OriginBuiltin []
canonPat (PLit l) = PLit l
canonPat (PTuple ps) = PCon tupleName OriginBuiltin (map canonPat ps)
canonPat (PCon c org args) = PCon c org (map canonPat args)
canonPat (PCons h t) = PCon consName OriginBuiltin [canonPat h, canonPat t]
canonPat (PList []) = PCon nilName OriginBuiltin []
canonPat (PList (h :: r)) =
  PCon consName OriginBuiltin [canonPat h, canonPat (PList r)]
canonPat (PAs _ _ _ p) = canonPat p
canonPat (PRng _ _ _) = PWild
canonPat (PRec _ _ _ _) = PWild
-- Lowering expands an or-pattern into candidates before any matrix is built;
-- were one to reach it, a wildcard re-tested at a guarded leaf
-- (`patNeedsGuard`) would still select the right arm.
canonPat (POr _) = PWild
canonPat (PAnn p _ | PLoc _ p) = canonPat p

-- ── matrix predicates / column analysis ────────────────────────────────────
allWild : List Pat -> Bool
allWild ps = allList isWildPat ps

rowHasCon : (List Pat, Int) -> Bool
rowHasCon ((PCon _ _ _) :: _, _) = True
rowHasCon _ = False

rowHasLit : (List Pat, Int) -> Bool
rowHasLit ((PLit _) :: _, _) = True
rowHasLit _ = False

dropHead : (List Pat, Int) -> (List Pat, Int)
dropHead (_ :: ps, i) = (ps, i)
dropHead ([], i) = ([], i)

-- distinct head constructors present in column 0, first-seen order, each with
-- its arity (uniform per name in a well-typed column).
distinctConHeads : List (List Pat, Int) -> List (String, Int)
distinctConHeads rows = dedupHeads (colHeads rows) omEmpty

colHeads : List (List Pat, Int) -> List (String, Int)
colHeads [] = []
colHeads (((PCon c _ args) :: _, _) :: rest) =
  (c, listLen args) :: colHeads rest
colHeads (_ :: rest) = colHeads rest

-- First-seen dedup by constructor name.  `seen` is an `OrdMap`-backed membership
-- set (O(log n) test/insert) rather than a growing `List` scanned with `contains`
-- per head — that scan was O(arms^2) on an N-arm match over an N-ctor type (#960).
-- The output is still built at each head's FIRST occurrence, recursing on `rest`
-- unchanged, so first-occurrence ordering is byte-identical to the old list form.
dedupHeads : List (String, Int) -> OrdMap Unit -> List (String, Int)
dedupHeads [] _ = []
dedupHeads ((c, a) :: rest) seen
  | omHasKey c seen = dedupHeads rest seen
  | otherwise = (c, a) :: dedupHeads rest (omInsert c () seen)

distinctLits : List (List Pat, Int) -> List Lit
distinctLits rows = dedupLits (colLits rows) omEmpty

colLits : List (List Pat, Int) -> List Lit
colLits [] = []
colLits (((PLit l) :: _, _) :: rest) = l :: colLits rest
colLits (_ :: rest) = colLits rest

-- First-seen dedup of the column's literal heads.  Mirrors #960's `dedupHeads`
-- fix: the old `seen` List scanned with `anyList (l == _)` per literal was
-- O(arms^2) on an N-arm literal match (a lexer/opcode/state-machine dispatch),
-- and — unlike `dedupHeads`' `contains` — the scan used the UNcounted `anyList`
-- AND each `Eq Lit` compare allocated, so the quadratic was invisible to the op
-- arm yet superlinear in allocation (#970).  `seen` is now an `OrdMap Unit`
-- membership set keyed by `litKey` (an injective, Eq-exact string render of the
-- literal): O(log n) test/insert.  The output is still built at each literal's
-- FIRST occurrence, recursing on `rest` unchanged, so first-occurrence order —
-- and therefore the emitted literal-switch — is byte-identical to the old form.
dedupLits : List Lit -> OrdMap Unit -> List Lit
dedupLits [] _ = []
dedupLits (l :: rest) seen =
  let k = litKey l
  match omHasKey k seen
    True => dedupLits rest seen
    False => l :: dedupLits rest (omInsert k () seen)

-- A total, injective, Eq-exact string key for a match-column literal.  Each
-- constructor gets a distinct one-char tag, so keys can never collide ACROSS
-- constructors (the tag partitions the space); WITHIN a constructor the render
-- is injective, so `litKey a == litKey b`  iff  `a == b` (derived `Eq Lit`) —
-- exactly the membership test the old `anyList (l == _)` performed, preserving
-- dedup semantics.  Float note: -0.0 is normalised to +0.0 (they are `Eq`-equal
-- and the old `==` deduped them); NaN cannot be written as a pattern literal so
-- its `NaN /= NaN` edge is unreachable here.  LBool/LUnit are canonicalised to
-- constructors before lowering (see `canonPat`), so those arms never reach this
-- function but are kept total.
litKey : Lit -> String
litKey (LInt n) = "i" ++ intToString n
litKey (LChar c) = "c" ++ c
litKey (LByte n) = "y" ++ intToString n
litKey (LString s) = "s" ++ s
litKey (LFloat f) = "f" ++ floatToString (normLitZero f)
litKey (LBool True) = "bT"
litKey (LBool False) = "bF"
litKey LUnit = "u"
litKey (LU64 hi lo) = "w\{intToString hi}.\{intToString lo}"
litKey (LI64 hi lo) = "i\{intToString hi}.\{intToString lo}"

-- collapse -0.0 to +0.0 so the float key matches `Eq Lit` (which treats them
-- equal); a no-op for every other value.
normLitZero : Float -> Float
normLitZero f = if f == 0.0 then 0.0 else f

-- ── matrix specialization / default (over index-carrying rows) ─────────────
filterMapRows : ((List Pat, Int) -> Option (List Pat, Int)) ->
  List (List Pat, Int) ->
  List (List Pat, Int)
filterMapRows _ [] = []
filterMapRows f (r :: rest) = match f r
  Some r2 => r2 :: filterMapRows f rest
  None => filterMapRows f rest

-- ── bucketing the rows of a matrix by head ────────────────────────────────
-- One pass puts each row in its head's bucket, and each branch then reads its own
-- bucket, so an N-arm switch costs O(N log N) and not a scan of the matrix per head
-- (#408).
--
-- The order of a branch's rows decides which arm a value selects, so a branch must
-- see its constructor's rows and the wildcard rows in matrix order.  Each row is
-- tagged with its ordinal, the wildcard rows are collected once, and a branch merges
-- the two by ordinal, which costs only the rows the branch receives.  The order of
-- the branches is the first-seen order of `distinctConHeads` and `distinctLits`.

-- A bucket's rows, or none.  Buckets are built by prepending, so a bucket reads
-- back in reverse row order and is `reverseL`'d at the branch (as in
-- `exhaust.mdk`'s `headBuckets`).
bucketRows : String ->
  OrdMap (List (Int, (List Pat, Int))) ->
  List (Int, (List Pat, Int))
bucketRows k m = optionOr [] (omLookup k m)

pushBucket : String ->
  (Int, (List Pat, Int)) ->
  OrdMap (List (Int, (List Pat, Int))) ->
  OrdMap (List (Int, (List Pat, Int)))
pushBucket k r m = omInsert k (r :: bucketRows k m) m

-- Rows grouped by column-0 constructor, head stripped to `args ++ rest` — i.e.
-- exactly the rows `specializeCon c` kept, for every `c` at once.  Non-`PCon`
-- rows (wildcards, literals, empty) still consume an ordinal so the numbering
-- stays aligned with `wildTailRows`.
conBuckets : Int ->
  List (List Pat, Int) ->
  OrdMap (List (Int, (List Pat, Int))) ->
  OrdMap (List (Int, (List Pat, Int)))
conBuckets _ [] acc = acc
conBuckets k (((PCon c _ args) :: rest, i) :: more) acc =
  conBuckets (k + 1) more (pushBucket c (k, (args ++ rest, i)) acc)
conBuckets k (_ :: more) acc = conBuckets (k + 1) more acc

-- The literal mirror.  Keyed by `litKey`, which is injective and `Eq`-exact, so
-- two literals share a bucket exactly when the old `litEq` compare accepted them
-- (`distinctLits` already deduped its heads by the same key).  That also retires
-- `litEq`: #970's O(arms²) allocating compares are gone with the rescan itself,
-- since a row is now keyed ONCE rather than compared once per distinct literal.
litBuckets : Int ->
  List (List Pat, Int) ->
  OrdMap (List (Int, (List Pat, Int))) ->
  OrdMap (List (Int, (List Pat, Int)))
litBuckets _ [] acc = acc
litBuckets k (((PLit l) :: rest, i) :: more) acc =
  litBuckets (k + 1) more (pushBucket (litKey l) (k, (rest, i)) acc)
litBuckets k (_ :: more) acc = litBuckets (k + 1) more acc

-- Column-0 wildcard rows, head stripped, tagged with the same ordinals
-- `conBuckets`/`litBuckets` assign.  The head's replacement wildcards are added
-- per branch by `padWildRow`, since the count is the branch's own arity.
wildTailRows : Int -> List (List Pat, Int) -> List (Int, (List Pat, Int))
wildTailRows _ [] = []
wildTailRows k ((PWild :: rest, i) :: more) =
  (k, (rest, i)) :: wildTailRows (k + 1) more
wildTailRows k (_ :: more) = wildTailRows (k + 1) more

padWildRow : Int -> (Int, (List Pat, Int)) -> (Int, (List Pat, Int))
padWildRow arity (k, (ps, i)) = (k, (replicate arity PWild ++ ps, i))

-- Interleave a branch's own rows with the wildcard rows by ordinal, restoring
-- matrix row order and dropping the tags.  Ordinals are unique (one per matrix
-- row) and both inputs are ascending, so this is a total, order-exact merge.
mergeByOrd : List (Int, (List Pat, Int)) ->
  List (Int, (List Pat, Int)) ->
  List (List Pat, Int)
mergeByOrd [] ys = map untagRow ys
mergeByOrd xs [] = map untagRow xs
mergeByOrd ((ka, ra) :: xs) ((kb, rb) :: ys) =
  if ka < kb then
    ra :: mergeByOrd xs ((kb, rb) :: ys)
  else
    rb :: mergeByOrd ((ka, ra) :: xs) ys

untagRow : (Int, (List Pat, Int)) -> (List Pat, Int)
untagRow (_, r) = r

-- the default matrix: rows whose head is a wildcard (head dropped); used for the
-- switch's default branch and (when column 0 is all wildcards) CTDrop.
defaultMatrix : List (List Pat, Int) -> List (List Pat, Int)
defaultMatrix rows = filterMapRows defRow rows

defRow : (List Pat, Int) -> Option (List Pat, Int)
defRow (PWild :: rest, i) = Some (rest, i)
defRow _ = None

-- ── small local helpers ────────────────────────────────────────────────────

export
compileArmsC : FailSite -> List CArm -> CTree
compileArmsC site arms = optionOr (CTFail site) (armsWithin site None arms)

armsWithin : FailSite -> Option Int -> List CArm -> Option CTree
armsWithin site bound arms =
  compileTreeWithin bound site (map carmHasGuard arms) (cInitialRows arms 0)

-- The decision of [arms] over [scrut], in as many trees as keep it small
-- (`ir.match_decision`).
export
decisionOver : FailSite -> CExpr -> List CArm -> CExpr
decisionOver site =
  boundedDecision (n => armsWithin site (Some n)) (compileArmsC site)

-- an arm whose pattern (recursively) contains PRng or PRec may not match the
-- scrutinee at the leaf even though the matrix treated it as a wildcard — the
-- tree leaf must therefore be a CTGuard (fall-through on matchPat failure) rather
-- than a CTLeaf (which assumes the pattern is guaranteed to match the scrutinee).
carmHasGuard : CArm -> Bool
carmHasGuard (CArm pat gs _) = isNonEmptyL gs || patNeedsGuard pat
carmHasGuard (CArmAlt pat gs _) = isNonEmptyL gs || patNeedsGuard pat

cInitialRows : List CArm -> Int -> List (List Pat, Int)
cInitialRows [] _ = []
cInitialRows (arm :: rest) i =
  ([canonPat (carmPat arm)], i) :: cInitialRows rest (i + 1)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "match_decision") ((mem "boundedDecision" false) (mem "carmPat" false) (mem "eraseByteGuard" false) (mem "eraseBytePat" false) (mem "withFailSite" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "Lit" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "Arm" true) (mem "TyConOrigin" true) (mem "guardMissName" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false) (mem "reverseL" false))))
(DTypeSig true "armTreeable" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armTreeable" ((PCon "Arm" (PVar "pat") PWild PWild)) (EApp (EVar "treeablePat") (EVar "pat")))
(DTypeSig false "treeablePat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "treeablePat" ((PCon "PWild")) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "args")))
(DFunDef false "treeablePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "&&" (EApp (EVar "treeablePat") (EVar "h")) (EApp (EVar "treeablePat") (EVar "t"))))
(DFunDef false "treeablePat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "treeablePat") (EVar "p")))
(DFunDef false "treeablePat" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAnn" PWild PWild)) (EVar "False"))
(DFunDef false "treeablePat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "treeablePat") (EVar "p")))
(DTypeSig true "patNeedsGuard" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patNeedsGuard" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "args")))
(DFunDef false "patNeedsGuard" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EVar "patNeedsGuard") (EVar "h")) (EApp (EVar "patNeedsGuard") (EVar "t"))))
(DFunDef false "patNeedsGuard" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patNeedsGuard") (EVar "p")))
(DFunDef false "patNeedsGuard" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PAnn" PWild PWild))) (EVar "False"))
(DTypeSig true "compileTree" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "compileTree" ((PVar "site") (PVar "guards") (PVar "rows")) (EApp (EApp (EVar "optionOr") (EApp (EVar "CTFail") (EVar "site"))) (EApp (EApp (EApp (EApp (EVar "compileTreeWithin") (EVar "None")) (EVar "site")) (EVar "guards")) (EVar "rows"))))
(DTypeSig false "compileTreeWithin" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "CTree")))))))
(DFunDef false "compileTreeWithin" ((PVar "bound") (PVar "site") (PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "spare") (EApp (EVar "Ref") (EApp (EApp (EVar "optionOr") (EVar "maxTreeNodes")) (EVar "bound")))) (DoLet false false (PVar "tree") (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EApp (EApp (EApp (EVar "guardSet") (ELit (LInt 0))) (EVar "guards")) (EVar "omEmpty"))) (EVar "rows"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EApp (EVar "isSome") (EVar "bound"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "tree")))))))
(DTypeSig false "maxTreeNodes" (TyCon "Int"))
(DFunDef false "maxTreeNodes" () (ELit (LInt 4611686018427387903)))
(DTypeSig false "guardSet" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "guardSet" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "True") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "False") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")))
(DTypeSig false "compileTreeG" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "compileTreeG" (PWild PWild (PList)) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DFunDef false "compileTreeG" ((PVar "spare") (PVar "guards") (PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EVar "givenUp") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "spare")) (EBinOp "-" (EUnOp "!" (EVar "spare")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "compileRows") (EVar "spare")) (EVar "guards")) (EVar "row")) (EVar "rest")) (EBinOp "::" (EVar "row") (EVar "rest")))))))
(DTypeSig false "givenUp" (TyCon "CTree"))
(DFunDef false "givenUp" () (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DTypeSig false "compileRows" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))))
(DFunDef false "compileRows" ((PVar "spare") (PVar "guards") (PTuple (PVar "pats") (PVar "i")) (PVar "rest") (PVar "rows")) (EIf (EApp (EVar "allWild") (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "leafOrGuard") (EVar "spare")) (EVar "guards")) (EVar "i")) (EVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasCon")) (EVar "rows")) (EApp (EApp (EApp (EVar "buildConSwitch") (EVar "spare")) (EVar "guards")) (EVar "rows")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasLit")) (EVar "rows")) (EApp (EApp (EApp (EVar "buildLitSwitch") (EVar "spare")) (EVar "guards")) (EVar "rows")) (EIf (EVar "otherwise") (EApp (EVar "CTDrop") (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EApp (EVar "map") (EVar "dropHead")) (EVar "rows")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "leafOrGuard" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))))
(DFunDef false "leafOrGuard" ((PVar "spare") (PVar "guards") (PVar "i") (PVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "guards")) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "CTLeaf") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildConSwitch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "buildConSwitch" ((PVar "spare") (PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "conBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "conBranch") (EVar "spare")) (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctConHeads") (EVar "rows")))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "conBranch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "CTBranch")))))))
(DFunDef false "conBranch" ((PVar "spare") (PVar "guards") (PVar "buckets") (PVar "wilds") (PTuple (PVar "c") (PVar "a"))) (EIf (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "decodeHead") (EVar "c")) (EVar "a"))) (EVar "givenUp")) (EIf (EVar "otherwise") (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "decodeHead") (EVar "c")) (EVar "a"))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EVar "c")) (EVar "buckets")))) (EApp (EApp (EVar "map") (EApp (EVar "padWildRow") (EVar "a"))) (EVar "wilds"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildLitSwitch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "buildLitSwitch" ((PVar "spare") (PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "litBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "litBranch") (EVar "spare")) (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctLits") (EVar "rows")))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "litBranch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyCon "Lit") (TyCon "CTBranch")))))))
(DFunDef false "litBranch" ((PVar "spare") (PVar "guards") (PVar "buckets") (PVar "wilds") (PVar "l")) (EIf (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EApp (EApp (EVar "CTBranch") (EApp (EVar "HLit") (EVar "l"))) (EVar "givenUp")) (EIf (EVar "otherwise") (EApp (EApp (EVar "CTBranch") (EApp (EVar "HLit") (EVar "l"))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EApp (EVar "litKey") (EVar "l"))) (EVar "buckets")))) (EVar "wilds")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "decodeHead" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "CHead"))))
(DFunDef false "decodeHead" ((PLit (LString "__cons__")) PWild) (EVar "HCons"))
(DFunDef false "decodeHead" ((PLit (LString "__nil__")) PWild) (EVar "HNil"))
(DFunDef false "decodeHead" ((PLit (LString "__unit__")) PWild) (EVar "HUnit"))
(DFunDef false "decodeHead" ((PLit (LString "__tuple__")) (PVar "a")) (EApp (EVar "HTuple") (EVar "a")))
(DFunDef false "decodeHead" ((PVar "c") (PVar "a")) (EApp (EApp (EVar "HCon") (EVar "c")) (EVar "a")))
(DTypeSig false "tupleName" (TyCon "String"))
(DFunDef false "tupleName" () (ELit (LString "__tuple__")))
(DTypeSig false "consName" (TyCon "String"))
(DFunDef false "consName" () (ELit (LString "__cons__")))
(DTypeSig false "nilName" (TyCon "String"))
(DFunDef false "nilName" () (ELit (LString "__nil__")))
(DTypeSig false "unitName" (TyCon "String"))
(DFunDef false "unitName" () (ELit (LString "__unit__")))
(DTypeSig true "eraseMissPat" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseMissPat" ((PAs "arm" (PCon "Arm" (PCon "PVar" (PVar "name") PWild PWild) (PVar "guards") (PVar "body")))) (EIf (EBinOp "==" (EVar "name") (EVar "guardMissName")) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "guards")) (EVar "body")) (EVar "arm")))
(DFunDef false "eraseMissPat" ((PVar "arm")) (EVar "arm"))
(DTypeSig true "eraseByteArm" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseByteArm" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "map") (EVar "eraseByteGuard")) (EVar "guards"))) (EVar "body")))
(DTypeSig true "canonPat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "canonPat" ((PCon "PVar" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PWild")) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "True")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "True"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "False")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "False"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LUnit"))) (EApp (EApp (EApp (EVar "PCon") (EVar "unitName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "canonPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "tupleName")) (EVar "OriginBuiltin")) (EApp (EApp (EVar "map") (EVar "canonPat")) (EVar "ps"))))
(DFunDef false "canonPat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "canonPat")) (EVar "args"))))
(DFunDef false "canonPat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EVar "t")))))
(DFunDef false "canonPat" ((PCon "PList" (PList))) (EApp (EApp (EApp (EVar "PCon") (EVar "nilName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PList" (PCons (PVar "h") (PVar "r")))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EApp (EVar "PList") (EVar "r"))))))
(DFunDef false "canonPat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "canonPat") (EVar "p")))
(DFunDef false "canonPat" ((PCon "PRng" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "POr" PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "canonPat") (EVar "p")))
(DTypeSig false "allWild" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allWild" ((PVar "ps")) (EApp (EApp (EVar "allList") (EVar "isWildPat")) (EVar "ps")))
(DTypeSig false "rowHasCon" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasCon" ((PTuple (PCons (PCon "PCon" PWild PWild PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasCon" (PWild) (EVar "False"))
(DTypeSig false "rowHasLit" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasLit" ((PTuple (PCons (PCon "PLit" PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasLit" (PWild) (EVar "False"))
(DTypeSig false "dropHead" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "dropHead" ((PTuple (PCons PWild (PVar "ps")) (PVar "i"))) (ETuple (EVar "ps") (EVar "i")))
(DFunDef false "dropHead" ((PTuple (PList) (PVar "i"))) (ETuple (EListLit) (EVar "i")))
(DTypeSig false "distinctConHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "distinctConHeads" ((PVar "rows")) (EApp (EApp (EVar "dedupHeads") (EApp (EVar "colHeads") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "colHeads" ((PList)) (EListLit))
(DFunDef false "colHeads" ((PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "colHeads") (EVar "rest"))))
(DFunDef false "colHeads" ((PCons PWild (PVar "rest"))) (EApp (EVar "colHeads") (EVar "rest")))
(DTypeSig false "dedupHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "dedupHeads" ((PList) PWild) (EListLit))
(DFunDef false "dedupHeads" ((PCons (PTuple (PVar "c") (PVar "a")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "c") (EVar "a")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "distinctLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "distinctLits" ((PVar "rows")) (EApp (EApp (EVar "dedupLits") (EApp (EVar "colLits") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "colLits" ((PList)) (EListLit))
(DFunDef false "colLits" ((PCons (PTuple (PCons (PCon "PLit" (PVar "l")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (EVar "l") (EApp (EVar "colLits") (EVar "rest"))))
(DFunDef false "colLits" ((PCons PWild (PVar "rest"))) (EApp (EVar "colLits") (EVar "rest")))
(DTypeSig false "dedupLits" (TyFun (TyApp (TyCon "List") (TyCon "Lit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "Lit")))))
(DFunDef false "dedupLits" ((PList) PWild) (EListLit))
(DFunDef false "dedupLits" ((PCons (PVar "l") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "litKey") (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (arm (PCon "True") () (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EVar "seen"))) (arm (PCon "False") () (EBinOp "::" (EVar "l") (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen")))))))))
(DTypeSig false "litKey" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litKey" ((PCon "LInt" (PVar "n"))) (EBinOp "++" (ELit (LString "i")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LChar" (PVar "c"))) (EBinOp "++" (ELit (LString "c")) (EVar "c")))
(DFunDef false "litKey" ((PCon "LByte" (PVar "n"))) (EBinOp "++" (ELit (LString "y")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LString" (PVar "s"))) (EBinOp "++" (ELit (LString "s")) (EVar "s")))
(DFunDef false "litKey" ((PCon "LFloat" (PVar "f"))) (EBinOp "++" (ELit (LString "f")) (EApp (EVar "floatToString") (EApp (EVar "normLitZero") (EVar "f")))))
(DFunDef false "litKey" ((PCon "LBool" (PCon "True"))) (ELit (LString "bT")))
(DFunDef false "litKey" ((PCon "LBool" (PCon "False"))) (ELit (LString "bF")))
(DFunDef false "litKey" ((PCon "LUnit")) (ELit (LString "u")))
(DFunDef false "litKey" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DTypeSig false "normLitZero" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "normLitZero" ((PVar "f")) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LFloat 0.0)) (EVar "f")))
(DTypeSig false "filterMapRows" (TyFun (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "filterMapRows" (PWild (PList)) (EListLit))
(DFunDef false "filterMapRows" ((PVar "f") (PCons (PVar "r") (PVar "rest"))) (EMatch (EApp (EVar "f") (EVar "r")) (arm (PCon "Some" (PVar "r2")) () (EBinOp "::" (EVar "r2") (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))))
(DTypeSig false "bucketRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "bucketRows" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))
(DTypeSig false "pushBucket" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "pushBucket" ((PVar "k") (PVar "r") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "bucketRows") (EVar "k")) (EVar "m")))) (EVar "m")))
(DTypeSig false "conBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "conBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "conBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EVar "c")) (ETuple (EVar "k") (ETuple (EBinOp "++" (EVar "args") (EVar "rest")) (EVar "i")))) (EVar "acc"))))
(DFunDef false "conBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "litBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "litBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "litBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PLit" (PVar "l")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EApp (EVar "litKey") (EVar "l"))) (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i")))) (EVar "acc"))))
(DFunDef false "litBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "wildTailRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "wildTailRows" (PWild (PList)) (EListLit))
(DFunDef false "wildTailRows" ((PVar "k") (PCons (PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i")) (PVar "more"))) (EBinOp "::" (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more"))))
(DFunDef false "wildTailRows" ((PVar "k") (PCons PWild (PVar "more"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")))
(DTypeSig false "padWildRow" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "padWildRow" ((PVar "arity") (PTuple (PVar "k") (PTuple (PVar "ps") (PVar "i")))) (ETuple (EVar "k") (ETuple (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")) (EVar "ps")) (EVar "i"))))
(DTypeSig false "mergeByOrd" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "mergeByOrd" ((PList) (PVar "ys")) (EApp (EApp (EVar "map") (EVar "untagRow")) (EVar "ys")))
(DFunDef false "mergeByOrd" ((PVar "xs") (PList)) (EApp (EApp (EVar "map") (EVar "untagRow")) (EVar "xs")))
(DFunDef false "mergeByOrd" ((PCons (PTuple (PVar "ka") (PVar "ra")) (PVar "xs")) (PCons (PTuple (PVar "kb") (PVar "rb")) (PVar "ys"))) (EIf (EBinOp "<" (EVar "ka") (EVar "kb")) (EBinOp "::" (EVar "ra") (EApp (EApp (EVar "mergeByOrd") (EVar "xs")) (EBinOp "::" (ETuple (EVar "kb") (EVar "rb")) (EVar "ys")))) (EBinOp "::" (EVar "rb") (EApp (EApp (EVar "mergeByOrd") (EBinOp "::" (ETuple (EVar "ka") (EVar "ra")) (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "untagRow" (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "untagRow" ((PTuple PWild (PVar "r"))) (EVar "r"))
(DTypeSig false "defaultMatrix" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defaultMatrix" ((PVar "rows")) (EApp (EApp (EVar "filterMapRows") (EVar "defRow")) (EVar "rows")))
(DTypeSig false "defRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defRow" ((PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i"))) (EApp (EVar "Some") (ETuple (EVar "rest") (EVar "i"))))
(DFunDef false "defRow" (PWild) (EVar "None"))
(DTypeSig true "compileArmsC" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))))
(DFunDef false "compileArmsC" ((PVar "site") (PVar "arms")) (EApp (EApp (EVar "optionOr") (EApp (EVar "CTFail") (EVar "site"))) (EApp (EApp (EApp (EVar "armsWithin") (EVar "site")) (EVar "None")) (EVar "arms"))))
(DTypeSig false "armsWithin" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree"))))))
(DFunDef false "armsWithin" ((PVar "site") (PVar "bound") (PVar "arms")) (EApp (EApp (EApp (EApp (EVar "compileTreeWithin") (EVar "bound")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "carmHasGuard")) (EVar "arms"))) (EApp (EApp (EVar "cInitialRows") (EVar "arms")) (ELit (LInt 0)))))
(DTypeSig true "decisionOver" (TyFun (TyCon "FailSite") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr")))))
(DFunDef false "decisionOver" ((PVar "site")) (EApp (EApp (EVar "boundedDecision") (ELam ((PVar "n")) (EApp (EApp (EVar "armsWithin") (EVar "site")) (EApp (EVar "Some") (EVar "n"))))) (EApp (EVar "compileArmsC") (EVar "site"))))
(DTypeSig false "carmHasGuard" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "carmHasGuard" ((PCon "CArm" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DFunDef false "carmHasGuard" ((PCon "CArmAlt" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DTypeSig false "cInitialRows" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "cInitialRows" ((PList) PWild) (EListLit))
(DFunDef false "cInitialRows" ((PCons (PVar "arm") (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EListLit (EApp (EVar "canonPat") (EApp (EVar "carmPat") (EVar "arm")))) (EVar "i")) (EApp (EApp (EVar "cInitialRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "match_decision") ((mem "boundedDecision" false) (mem "carmPat" false) (mem "eraseByteGuard" false) (mem "eraseBytePat" false) (mem "withFailSite" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "Lit" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "Arm" true) (mem "TyConOrigin" true) (mem "guardMissName" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false) (mem "reverseL" false))))
(DTypeSig true "armTreeable" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armTreeable" ((PCon "Arm" (PVar "pat") PWild PWild)) (EApp (EVar "treeablePat") (EVar "pat")))
(DTypeSig false "treeablePat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "treeablePat" ((PCon "PWild")) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "args")))
(DFunDef false "treeablePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "&&" (EApp (EVar "treeablePat") (EVar "h")) (EApp (EVar "treeablePat") (EVar "t"))))
(DFunDef false "treeablePat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "treeablePat") (EVar "p")))
(DFunDef false "treeablePat" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAnn" PWild PWild)) (EVar "False"))
(DFunDef false "treeablePat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "treeablePat") (EVar "p")))
(DTypeSig true "patNeedsGuard" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patNeedsGuard" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "args")))
(DFunDef false "patNeedsGuard" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EVar "patNeedsGuard") (EVar "h")) (EApp (EVar "patNeedsGuard") (EVar "t"))))
(DFunDef false "patNeedsGuard" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patNeedsGuard") (EVar "p")))
(DFunDef false "patNeedsGuard" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PAnn" PWild PWild))) (EVar "False"))
(DTypeSig true "compileTree" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "compileTree" ((PVar "site") (PVar "guards") (PVar "rows")) (EApp (EApp (EVar "optionOr") (EApp (EVar "CTFail") (EVar "site"))) (EApp (EApp (EApp (EApp (EVar "compileTreeWithin") (EVar "None")) (EVar "site")) (EVar "guards")) (EVar "rows"))))
(DTypeSig false "compileTreeWithin" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "CTree")))))))
(DFunDef false "compileTreeWithin" ((PVar "bound") (PVar "site") (PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "spare") (EApp (EVar "Ref") (EApp (EApp (EVar "optionOr") (EVar "maxTreeNodes")) (EVar "bound")))) (DoLet false false (PVar "tree") (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EApp (EApp (EApp (EVar "guardSet") (ELit (LInt 0))) (EVar "guards")) (EVar "omEmpty"))) (EVar "rows"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EApp (EVar "isSome") (EVar "bound"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "tree")))))))
(DTypeSig false "maxTreeNodes" (TyCon "Int"))
(DFunDef false "maxTreeNodes" () (ELit (LInt 4611686018427387903)))
(DTypeSig false "guardSet" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "guardSet" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "True") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "False") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")))
(DTypeSig false "compileTreeG" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "compileTreeG" (PWild PWild (PList)) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DFunDef false "compileTreeG" ((PVar "spare") (PVar "guards") (PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EVar "givenUp") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "spare")) (EBinOp "-" (EUnOp "!" (EVar "spare")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "compileRows") (EVar "spare")) (EVar "guards")) (EVar "row")) (EVar "rest")) (EBinOp "::" (EVar "row") (EVar "rest")))))))
(DTypeSig false "givenUp" (TyCon "CTree"))
(DFunDef false "givenUp" () (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DTypeSig false "compileRows" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))))
(DFunDef false "compileRows" ((PVar "spare") (PVar "guards") (PTuple (PVar "pats") (PVar "i")) (PVar "rest") (PVar "rows")) (EIf (EApp (EVar "allWild") (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "leafOrGuard") (EVar "spare")) (EVar "guards")) (EVar "i")) (EVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasCon")) (EVar "rows")) (EApp (EApp (EApp (EVar "buildConSwitch") (EVar "spare")) (EVar "guards")) (EVar "rows")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasLit")) (EVar "rows")) (EApp (EApp (EApp (EVar "buildLitSwitch") (EVar "spare")) (EVar "guards")) (EVar "rows")) (EIf (EVar "otherwise") (EApp (EVar "CTDrop") (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EApp (EMethodRef "map") (EVar "dropHead")) (EVar "rows")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "leafOrGuard" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))))
(DFunDef false "leafOrGuard" ((PVar "spare") (PVar "guards") (PVar "i") (PVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "guards")) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "CTLeaf") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildConSwitch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "buildConSwitch" ((PVar "spare") (PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "conBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "conBranch") (EVar "spare")) (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctConHeads") (EVar "rows")))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "conBranch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "CTBranch")))))))
(DFunDef false "conBranch" ((PVar "spare") (PVar "guards") (PVar "buckets") (PVar "wilds") (PTuple (PVar "c") (PVar "a"))) (EIf (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "decodeHead") (EVar "c")) (EVar "a"))) (EVar "givenUp")) (EIf (EVar "otherwise") (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "decodeHead") (EVar "c")) (EVar "a"))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EVar "c")) (EVar "buckets")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "padWildRow") (EVar "a"))) (EVar "wilds"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildLitSwitch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "buildLitSwitch" ((PVar "spare") (PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "litBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "litBranch") (EVar "spare")) (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctLits") (EVar "rows")))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "litBranch" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyCon "Lit") (TyCon "CTBranch")))))))
(DFunDef false "litBranch" ((PVar "spare") (PVar "guards") (PVar "buckets") (PVar "wilds") (PVar "l")) (EIf (EBinOp "<" (EUnOp "!" (EVar "spare")) (ELit (LInt 0))) (EApp (EApp (EVar "CTBranch") (EApp (EVar "HLit") (EVar "l"))) (EVar "givenUp")) (EIf (EVar "otherwise") (EApp (EApp (EVar "CTBranch") (EApp (EVar "HLit") (EVar "l"))) (EApp (EApp (EApp (EVar "compileTreeG") (EVar "spare")) (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EApp (EVar "litKey") (EVar "l"))) (EVar "buckets")))) (EVar "wilds")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "decodeHead" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "CHead"))))
(DFunDef false "decodeHead" ((PLit (LString "__cons__")) PWild) (EVar "HCons"))
(DFunDef false "decodeHead" ((PLit (LString "__nil__")) PWild) (EVar "HNil"))
(DFunDef false "decodeHead" ((PLit (LString "__unit__")) PWild) (EVar "HUnit"))
(DFunDef false "decodeHead" ((PLit (LString "__tuple__")) (PVar "a")) (EApp (EVar "HTuple") (EVar "a")))
(DFunDef false "decodeHead" ((PVar "c") (PVar "a")) (EApp (EApp (EVar "HCon") (EVar "c")) (EVar "a")))
(DTypeSig false "tupleName" (TyCon "String"))
(DFunDef false "tupleName" () (ELit (LString "__tuple__")))
(DTypeSig false "consName" (TyCon "String"))
(DFunDef false "consName" () (ELit (LString "__cons__")))
(DTypeSig false "nilName" (TyCon "String"))
(DFunDef false "nilName" () (ELit (LString "__nil__")))
(DTypeSig false "unitName" (TyCon "String"))
(DFunDef false "unitName" () (ELit (LString "__unit__")))
(DTypeSig true "eraseMissPat" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseMissPat" ((PAs "arm" (PCon "Arm" (PCon "PVar" (PVar "name") PWild PWild) (PVar "guards") (PVar "body")))) (EIf (EBinOp "==" (EVar "name") (EVar "guardMissName")) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "guards")) (EVar "body")) (EVar "arm")))
(DFunDef false "eraseMissPat" ((PVar "arm")) (EVar "arm"))
(DTypeSig true "eraseByteArm" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseByteArm" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EVar "eraseByteGuard")) (EVar "guards"))) (EVar "body")))
(DTypeSig true "canonPat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "canonPat" ((PCon "PVar" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PWild")) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "True")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "True"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "False")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "False"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LUnit"))) (EApp (EApp (EApp (EVar "PCon") (EVar "unitName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "canonPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "tupleName")) (EVar "OriginBuiltin")) (EApp (EApp (EMethodRef "map") (EVar "canonPat")) (EVar "ps"))))
(DFunDef false "canonPat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "canonPat")) (EVar "args"))))
(DFunDef false "canonPat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EVar "t")))))
(DFunDef false "canonPat" ((PCon "PList" (PList))) (EApp (EApp (EApp (EVar "PCon") (EVar "nilName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PList" (PCons (PVar "h") (PVar "r")))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EApp (EVar "PList") (EVar "r"))))))
(DFunDef false "canonPat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "canonPat") (EVar "p")))
(DFunDef false "canonPat" ((PCon "PRng" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "POr" PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "canonPat") (EVar "p")))
(DTypeSig false "allWild" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allWild" ((PVar "ps")) (EApp (EApp (EVar "allList") (EVar "isWildPat")) (EVar "ps")))
(DTypeSig false "rowHasCon" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasCon" ((PTuple (PCons (PCon "PCon" PWild PWild PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasCon" (PWild) (EVar "False"))
(DTypeSig false "rowHasLit" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasLit" ((PTuple (PCons (PCon "PLit" PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasLit" (PWild) (EVar "False"))
(DTypeSig false "dropHead" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "dropHead" ((PTuple (PCons PWild (PVar "ps")) (PVar "i"))) (ETuple (EVar "ps") (EVar "i")))
(DFunDef false "dropHead" ((PTuple (PList) (PVar "i"))) (ETuple (EListLit) (EVar "i")))
(DTypeSig false "distinctConHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "distinctConHeads" ((PVar "rows")) (EApp (EApp (EVar "dedupHeads") (EApp (EVar "colHeads") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "colHeads" ((PList)) (EListLit))
(DFunDef false "colHeads" ((PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "colHeads") (EVar "rest"))))
(DFunDef false "colHeads" ((PCons PWild (PVar "rest"))) (EApp (EVar "colHeads") (EVar "rest")))
(DTypeSig false "dedupHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "dedupHeads" ((PList) PWild) (EListLit))
(DFunDef false "dedupHeads" ((PCons (PTuple (PVar "c") (PVar "a")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "c") (EVar "a")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "distinctLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "distinctLits" ((PVar "rows")) (EApp (EApp (EVar "dedupLits") (EApp (EVar "colLits") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "colLits" ((PList)) (EListLit))
(DFunDef false "colLits" ((PCons (PTuple (PCons (PCon "PLit" (PVar "l")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (EVar "l") (EApp (EVar "colLits") (EVar "rest"))))
(DFunDef false "colLits" ((PCons PWild (PVar "rest"))) (EApp (EVar "colLits") (EVar "rest")))
(DTypeSig false "dedupLits" (TyFun (TyApp (TyCon "List") (TyCon "Lit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "Lit")))))
(DFunDef false "dedupLits" ((PList) PWild) (EListLit))
(DFunDef false "dedupLits" ((PCons (PVar "l") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "litKey") (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (arm (PCon "True") () (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EVar "seen"))) (arm (PCon "False") () (EBinOp "::" (EVar "l") (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen")))))))))
(DTypeSig false "litKey" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litKey" ((PCon "LInt" (PVar "n"))) (EBinOp "++" (ELit (LString "i")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LChar" (PVar "c"))) (EBinOp "++" (ELit (LString "c")) (EVar "c")))
(DFunDef false "litKey" ((PCon "LByte" (PVar "n"))) (EBinOp "++" (ELit (LString "y")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LString" (PVar "s"))) (EBinOp "++" (ELit (LString "s")) (EVar "s")))
(DFunDef false "litKey" ((PCon "LFloat" (PVar "f"))) (EBinOp "++" (ELit (LString "f")) (EApp (EVar "floatToString") (EApp (EVar "normLitZero") (EVar "f")))))
(DFunDef false "litKey" ((PCon "LBool" (PCon "True"))) (ELit (LString "bT")))
(DFunDef false "litKey" ((PCon "LBool" (PCon "False"))) (ELit (LString "bF")))
(DFunDef false "litKey" ((PCon "LUnit")) (ELit (LString "u")))
(DFunDef false "litKey" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DTypeSig false "normLitZero" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "normLitZero" ((PVar "f")) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LFloat 0.0)) (EVar "f")))
(DTypeSig false "filterMapRows" (TyFun (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "filterMapRows" (PWild (PList)) (EListLit))
(DFunDef false "filterMapRows" ((PVar "f") (PCons (PVar "r") (PVar "rest"))) (EMatch (EApp (EVar "f") (EVar "r")) (arm (PCon "Some" (PVar "r2")) () (EBinOp "::" (EVar "r2") (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))))
(DTypeSig false "bucketRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "bucketRows" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))
(DTypeSig false "pushBucket" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "pushBucket" ((PVar "k") (PVar "r") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "bucketRows") (EVar "k")) (EVar "m")))) (EVar "m")))
(DTypeSig false "conBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "conBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "conBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EVar "c")) (ETuple (EVar "k") (ETuple (EBinOp "++" (EVar "args") (EVar "rest")) (EVar "i")))) (EVar "acc"))))
(DFunDef false "conBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "litBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "litBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "litBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PLit" (PVar "l")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EApp (EVar "litKey") (EVar "l"))) (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i")))) (EVar "acc"))))
(DFunDef false "litBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "wildTailRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "wildTailRows" (PWild (PList)) (EListLit))
(DFunDef false "wildTailRows" ((PVar "k") (PCons (PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i")) (PVar "more"))) (EBinOp "::" (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more"))))
(DFunDef false "wildTailRows" ((PVar "k") (PCons PWild (PVar "more"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")))
(DTypeSig false "padWildRow" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "padWildRow" ((PVar "arity") (PTuple (PVar "k") (PTuple (PVar "ps") (PVar "i")))) (ETuple (EVar "k") (ETuple (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")) (EVar "ps")) (EVar "i"))))
(DTypeSig false "mergeByOrd" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "mergeByOrd" ((PList) (PVar "ys")) (EApp (EApp (EMethodRef "map") (EVar "untagRow")) (EVar "ys")))
(DFunDef false "mergeByOrd" ((PVar "xs") (PList)) (EApp (EApp (EMethodRef "map") (EVar "untagRow")) (EVar "xs")))
(DFunDef false "mergeByOrd" ((PCons (PTuple (PVar "ka") (PVar "ra")) (PVar "xs")) (PCons (PTuple (PVar "kb") (PVar "rb")) (PVar "ys"))) (EIf (EBinOp "<" (EVar "ka") (EVar "kb")) (EBinOp "::" (EVar "ra") (EApp (EApp (EVar "mergeByOrd") (EVar "xs")) (EBinOp "::" (ETuple (EVar "kb") (EVar "rb")) (EVar "ys")))) (EBinOp "::" (EVar "rb") (EApp (EApp (EVar "mergeByOrd") (EBinOp "::" (ETuple (EVar "ka") (EVar "ra")) (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "untagRow" (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "untagRow" ((PTuple PWild (PVar "r"))) (EVar "r"))
(DTypeSig false "defaultMatrix" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defaultMatrix" ((PVar "rows")) (EApp (EApp (EVar "filterMapRows") (EVar "defRow")) (EVar "rows")))
(DTypeSig false "defRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defRow" ((PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i"))) (EApp (EVar "Some") (ETuple (EVar "rest") (EVar "i"))))
(DFunDef false "defRow" (PWild) (EVar "None"))
(DTypeSig true "compileArmsC" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))))
(DFunDef false "compileArmsC" ((PVar "site") (PVar "arms")) (EApp (EApp (EVar "optionOr") (EApp (EVar "CTFail") (EVar "site"))) (EApp (EApp (EApp (EVar "armsWithin") (EVar "site")) (EVar "None")) (EVar "arms"))))
(DTypeSig false "armsWithin" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "Option") (TyCon "CTree"))))))
(DFunDef false "armsWithin" ((PVar "site") (PVar "bound") (PVar "arms")) (EApp (EApp (EApp (EApp (EVar "compileTreeWithin") (EVar "bound")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "carmHasGuard")) (EVar "arms"))) (EApp (EApp (EVar "cInitialRows") (EVar "arms")) (ELit (LInt 0)))))
(DTypeSig true "decisionOver" (TyFun (TyCon "FailSite") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr")))))
(DFunDef false "decisionOver" ((PVar "site")) (EApp (EApp (EVar "boundedDecision") (ELam ((PVar "n")) (EApp (EApp (EVar "armsWithin") (EVar "site")) (EApp (EVar "Some") (EVar "n"))))) (EApp (EVar "compileArmsC") (EVar "site"))))
(DTypeSig false "carmHasGuard" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "carmHasGuard" ((PCon "CArm" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DFunDef false "carmHasGuard" ((PCon "CArmAlt" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DTypeSig false "cInitialRows" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "cInitialRows" ((PList) PWild) (EListLit))
(DFunDef false "cInitialRows" ((PCons (PVar "arm") (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EListLit (EApp (EVar "canonPat") (EApp (EVar "carmPat") (EVar "arm")))) (EVar "i")) (EApp (EApp (EVar "cInitialRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
