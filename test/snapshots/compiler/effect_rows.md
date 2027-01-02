# META
source_lines=595
stages=DESUGAR,MARK
# SOURCE
-- Effect atoms and rows. An atom is a resolved label refined by an authority
-- term; a row is a finite label map plus an optional tail. Two atoms on one
-- label are never two members: they collapse to one by the authority join.
-- A row's tail is a DAG of cells; a join retains every member's atoms, since
-- compressing it to only its unbound leaves would erase effects.

import support.util.{anyList, contains, filterList, joinWith, listLen, reverseL}
import support.opcount.{opBump}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import types.effect_domain.{Param}
import types.effect_authority.{
  Authority(..), Authvar, GrantShape(..), authJoin, authJoinOnto, authSub,
  authDomainTop, authvarDefaultName, authvarName, authGrantShape, authIsTop,
  authNorm, renderAuthorityWith
}
import frontend.ast.{TyConOrigin(..)}
import map.{Map, entries, has, insert}

-- A label is its spelling together with the identity of the declaration it
-- names: `OriginBuiltin` for the language's own labels, the declaring module
-- for a user `effect`, unresolved in a flat program. The key an atom map uses
-- is the identity, so two modules' same-spelled labels are two atoms.
public export data EffLabel = EffLabel String TyConOrigin

public export data Atom = Atom EffLabel Authority

export
effLabelName : EffLabel -> String
effLabelName (EffLabel n _) = n

export
effLabelOrigin : EffLabel -> TyConOrigin
effLabelOrigin (EffLabel _ o) = o

-- User vocabulary, never a constructor spelling (ERROR-QUALITY.md §1).
export
originPhrase : TyConOrigin -> String
originPhrase (OriginModule "core") = "the prelude"
originPhrase (OriginModule "__user__") = "this program"
originPhrase (OriginModule m) = "module `\{m}`"
originPhrase OriginBuiltin = "the language itself"
originPhrase OriginUnresolved = "an unknown module"

-- `originPhrase` for a report about the module [here], whose own declarations are of
-- the program the reader has open whatever name the driver gave it.
export
originPhraseIn : String -> TyConOrigin -> String
originPhraseIn here (OriginModule m)
  | m == here = "this program"
originPhraseIn _ origin = originPhrase origin

export
labelKey : EffLabel -> String
labelKey (EffLabel n o) = match o
  OriginModule m => "\{m}::\{n}"
  _ => n

export
builtinLabel : String -> EffLabel
builtinLabel n = EffLabel n OriginBuiltin

export
atomLabel : Atom -> String
atomLabel (Atom l _) = effLabelName l

export
atomLabelOf : Atom -> EffLabel
atomLabelOf (Atom l _) = l

export
atomKey : Atom -> String
atomKey (Atom l _) = labelKey l

export
atomAuth : Atom -> Authority
atomAuth (Atom _ a) = a

-- The labels whose calls the runtime holds to the bounds in force. A comment or
-- name that says "file bound" means a bound on any of them.
export
runtimeBoundLabels : List String
runtimeBoundLabels = ["FileRead", "FileWrite", "Exec", "Net"]

-- The file bounds the atoms of [row] name, as (label, elements): what a run
-- of the row is held to when nothing is left to instantiate its tail.  The
-- elements are a grant's (`grantTerm`): a bound that admits nothing is the
-- one empty element.
export
rowFileBounds : EffRow -> List (String, List String)
rowFileBounds row =
  flatMap
    (atom =>
      if narrowFileAtom atom then
        [
          (
            atomLabel atom,
            match authGrantShape (atomAuth atom)
              GrantParts (elems@(_ :: _)) _ => elems
              _ => [""],
          ),
        ]
      else
        [])
    (fst (rowFlat row))

export
narrowFileAtom : Atom -> Bool
narrowFileAtom atom = match atomLabelOf atom
  EffLabel label OriginBuiltin =>
    contains label runtimeBoundLabels && not (authIsTop (atomAuth atom))
  _ => False

export
atomBuiltin : String -> Param -> Atom
atomBuiltin n p = Atom (builtinLabel n) (AConst p)

export
atomWith : EffLabel -> Param -> Atom
atomWith l p = Atom l (AConst p)

-- Rendering order is by spelling first, then by identity, so a row prints the
-- way it always has and only a genuine same-spelling collision orders by module.
sortKey : Atom -> String
sortKey a = "\{atomLabel a} \{atomKey a}"

export
renderAtom : Atom -> String
renderAtom a = renderAtomWith authvarDefaultName a

-- An atom whose authority is a symbolic join renders as one atom per operand
-- (`FileWrite dst, FileWrite src`), the spelling a signature writes and the
-- parser folds back into one atom; the join form ` (a | b)` is not one.  The
-- empty authority (a least solution nothing bounded below) keeps its label
-- and renders ` {}`, the empty set: a label must never vanish from a row.
renderAtomWith : (Ref Authvar -> String) -> Atom -> String
renderAtomWith name a = labelledAtom name (atomLabel a) a

-- [a] with its label written [label].
labelledAtom : (Ref Authvar -> String) -> String -> Atom -> String
labelledAtom name label a = match authNorm (atomAuth a)
  AJoin [] => label ++ renderAuthorityWith name (AJoin [])
  AJoin ms => joinWith ", " (map (m => label ++ renderAuthorityWith name m) ms)
  q => label ++ renderAuthorityWith name q

-- One entry of a row as it prints: its label, and the text of the whole entry, which
-- is the label alone where the entry holds the label with no bound.
public export data RowEntry = RowEntry { reLabel : String, reText : String }

export
entriesText : List RowEntry -> String
entriesText entries = joinWith ", " (map (e => e.reText) entries)

-- Each atom of the normal row [atoms] with its entry.  Two labels of one spelling
-- stand side by side in a normal row, and each that a module declares is written with
-- its module there.
atomEntries : (Ref Authvar -> String) -> List Atom -> List (Atom, RowEntry)
atomEntries name atoms = go "" atoms
  where
    go _ [] = []
    go before (a :: rest) =
      let spelling = atomLabel a
      let after = match rest
        next :: _ => atomLabel next
        [] => ""
      let isShared = spelling == before || spelling == after
      let label = if isShared then moduleLabel (atomLabelOf a) else spelling
      let entry =
        RowEntry { reLabel = label, reText = labelledAtom name label a }
      (a, entry) :: go spelling rest

-- A label with the module that declares it, as a manifest's key names it.
moduleLabel : EffLabel -> String
moduleLabel (EffLabel n (OriginModule "__user__")) = "this program's \{n}"
moduleLabel (EffLabel n (OriginModule m)) = "\{m}.\{n}"
moduleLabel (EffLabel n _) = n

export
renderAtoms : List Atom -> String
renderAtoms atoms = renderAtomsWith authvarDefaultName atoms

-- [atoms] as a message tells a reader to write them.  An authority that still
-- names a variable no signature wrote has no spelling, so its atom is shown
-- at the whole domain, which is what a signature must declare to admit it.
export
atomsAsWritten : List Atom -> List Atom
atomsAsWritten atoms = map atomAsWritten atoms

atomAsWritten : Atom -> Atom
atomAsWritten (Atom l q)
  | namesUnwritten (authNorm q) = Atom l (AConst (authDomainTop q))
  | otherwise = Atom l q

namesUnwritten : Authority -> Bool
namesUnwritten (AVar cell) = isNone (authvarName cell)
namesUnwritten (AJoin ms) = anyList namesUnwritten ms
namesUnwritten (AProduct axes) = anyList (a => namesUnwritten (snd a)) axes
namesUnwritten (AConst _) = False

-- The twelve host labels: the labels a written `IO` stands for where the
-- target grants them all.  `FFI` is not one of them: `<IO>` must not cover an
-- `<FFI>`-performing body, because FFI crosses a trust boundary the shorthand
-- is not meant to paper over (#2071).
export
hostLabels : List String
hostLabels = [
  "Stdout",
  "Stderr",
  "Stdin",
  "Clock",
  "Env",
  "Exec",
  "Rand",
  "FileRead",
  "FileWrite",
  "FileLink",
  "Net",
  "Signal",
]

-- The row label by label, never as `IO`.
export
rowEntriesListed : List Atom -> List RowEntry
rowEntriesListed atoms =
  map snd (atomEntries authvarDefaultName (atomsNorm atoms))

-- A row that holds every host label over its whole domain prints them as the
-- shorthand that writes them, `IO`, in the place a label of that name would
-- take among whatever else the row holds.  Fewer than all of them print one by
-- one: `IO` on a target that grants fewer is not what a reader of `IO` expects.
export
rowEntries : List Atom -> List RowEntry
rowEntries atoms = rowEntriesWith authvarDefaultName atoms

export
renderAtomsWith : (Ref Authvar -> String) -> List Atom -> String
renderAtomsWith name atoms = entriesText (rowEntriesWith name atoms)

rowEntriesWith : (Ref Authvar -> String) -> List Atom -> List RowEntry
rowEntriesWith name atoms =
  let normal = atomsNorm atoms
  let entries = atomEntries name normal
  let every = listLen hostLabels
  if listLen normal >= every
    && listLen (filterList wholeHostAtom normal) == every then
    let rest = filterList (t => not (wholeHostAtom (fst t))) entries
    map snd (filterList (t => atomKey (fst t) < "IO") rest)
      ++ [RowEntry { reLabel = "IO", reText = "IO" }]
      ++ map snd (filterList (t => atomKey (fst t) >= "IO") rest)
  else
    map snd entries

wholeHostAtom : Atom -> Bool
wholeHostAtom atom = match atomLabelOf atom
  EffLabel label OriginBuiltin =>
    authIsTop (atomAuth atom) && anyList (== label) hostLabels
  _ => False

atomInsert : Atom -> List Atom -> List Atom
atomInsert x [] = [x]
atomInsert x (y :: ys) = match stringCompare (sortKey x) (sortKey y)
  Lt => x :: y :: ys
  Eq => Atom (atomLabelOf y) (authJoin (atomAuth x) (atomAuth y)) :: ys
  Gt => y :: atomInsert x ys

export
atomsNorm : List Atom -> List Atom
atomsNorm [] = []
atomsNorm [x] = [x]
atomsNorm [x, y] = atomInsert y [x]
atomsNorm [x, y, z] = atomInsert z (atomInsert y [x])
atomsNorm xs = atomsFromIndex (atomIndex xs omEmpty)

-- Rows normally contain one or two labels, where a tree would be needless
-- allocation. Once a row grows past that fixed small case, index by the sort
-- key. The map's in-order keys also retain the canonical rendering order.
-- A label's authorities are gathered latest first and joined at the end, a
-- later occurrence onto the earlier ones as `atomInsert` joins them.
atomIndex : List Atom -> OrdMap Gathered -> OrdMap Gathered
atomIndex [] m = m
atomIndex (x :: xs) m =
  let k = sortKey x
  let next = match omLookup k m
    None => Gathered (atomLabelOf x) [atomAuth x]
    Some (Gathered label auths) => Gathered label (atomAuth x :: auths)
  atomIndex xs (omInsert k next m)

-- One label's first spelling and the authorities it was written at.
data Gathered = Gathered EffLabel (List Authority)

joinGathered : Gathered -> Atom
joinGathered (Gathered label [auth]) = Atom label auth
joinGathered (Gathered label auths) = Atom label (authJoinOnto auths)

atomIndexFirst : List Atom -> OrdMap Atom -> OrdMap Atom
atomIndexFirst [] m = m
atomIndexFirst (x :: xs) m = match omLookup (sortKey x) m
  None => atomIndexFirst xs (omInsert (sortKey x) x m)
  Some _ => atomIndexFirst xs m

atomsFromIndex : OrdMap Gathered -> List Atom
atomsFromIndex m = map (kv => joinGathered (snd kv)) (entries m)

export
atomsUnion : List Atom -> List Atom -> List Atom
atomsUnion a b = atomsNorm (a ++ b)

-- The atoms of [xs] not proven covered by [ys]: a label absent from [ys], or
-- present with an authority that does not provably cover. A symbolic pair
-- that cannot be decided yet stays in the difference; the caller decides
-- whether that is an escape or a pending obligation.
export
atomsDiff : List Atom -> List Atom -> List Atom
atomsDiff [] _ = []
atomsDiff xs [] = xs
atomsDiff [x] ys = atomsDiffOne x ys
atomsDiff [x, y] ys = atomsDiffOne x ys ++ atomsDiffOne y ys
atomsDiff xs [y] = atomsDiffOneAgainst xs y
atomsDiff xs ys = reverseL (atomsDiffIndexed xs (atomIndexFirst ys omEmpty) [])

atomsDiffOne : Atom -> List Atom -> List Atom
atomsDiffOne x ys = match findAtom (atomKey x) ys
  None => [x]
  Some y => if authSub (atomAuth x) (atomAuth y) then [] else [x]

atomsDiffOneAgainst : List Atom -> Atom -> List Atom
atomsDiffOneAgainst xs y = reverseL (atomsDiffOneAgainstGo xs y [])

atomsDiffOneAgainstGo : List Atom -> Atom -> List Atom -> List Atom
atomsDiffOneAgainstGo [] _ acc = acc
atomsDiffOneAgainstGo (x :: xs) y acc =
  if atomKey x == atomKey y && authSub (atomAuth x) (atomAuth y) then
    atomsDiffOneAgainstGo xs y acc
  else
    atomsDiffOneAgainstGo xs y (x :: acc)

atomsDiffIndexed : List Atom -> OrdMap Atom -> List Atom -> List Atom
atomsDiffIndexed [] _ acc = acc
atomsDiffIndexed (x :: xs) index acc = match omLookup (sortKey x) index
  Some y =>
    if authSub (atomAuth x) (atomAuth y) then
      atomsDiffIndexed xs index acc
    else
      atomsDiffIndexed xs index (x :: acc)
  None => atomsDiffIndexed xs index (x :: acc)

-- The atom whose label has identity key [k], by first occurrence.
export
findAtom : String -> List Atom -> Option Atom
findAtom k atoms = find (y => k == atomKey y) atoms

-- ── rows ──────────────────────────────────────────────────────────────────

public export data EffRow = EffRow (List Atom) (Option (Ref Effvar))

-- the empty closed row — a pure arrow
export
pureRow : EffRow
pureRow = EffRow [] None

public export data Effvar =
  | EUnbound Int Int
  | ELink Int EffRow
  | EJoin Int Int (List (Ref Effvar))
  | ESummary Int Int Int

export
effrowNorm : EffRow -> EffRow
effrowNorm (row@(EffRow _ None)) = row
effrowNorm (row@(EffRow _ (Some cell))) = match !cell
  EUnbound _ _ => row
  ESummary _ _ _ => row
  _ =>
    let (labels, members) = rowFlat row
    match members
      [] => EffRow labels None
      [member] => EffRow labels (Some member)
      _ => EffRow labels (Some (rowRepresentative cell))

-- After flattening leaves more than one tail, the tail-chain representative
-- must be a join. Returning an ELink here would hide that fact from solvers.
rowRepresentative : Ref Effvar -> Ref Effvar
rowRepresentative cell = match !cell
  ELink _ (EffRow _ (Some next)) => rowRepresentative next
  _ => cell

-- Compress link chains without expanding joins. Expanding a shared join here
-- would start a fresh visited set for each incoming link and defeat DAG sharing.
-- Only empty-prefix links can share a normalized suffix without copying its
-- atoms. Stop before a labelled node to retain its shared identity. Materializing every suffix of a
-- distinct-label chain would allocate quadratically. rowFlat joins them once.
compressLink : Ref Effvar -> EffRow -> EffRow
compressLink cell (row@(EffRow [] (Some next))) = match !next
  ELink _ (nextRow@(EffRow [] _)) =>
    let target = compressLink next nextRow
    linkRow cell target
    target
  _ => row
compressLink _ row = row

export
effrowLabels : EffRow -> List Atom
effrowLabels r = match effrowNorm r
  EffRow labels _ => labels

-- Sequencing is a join, never an equation between the performed computations.
-- The allocator supplies a request-owned join identity; input cells are read
-- but not linked, closed or narrowed by effect accumulation.
export
joinRows : (List (Ref Effvar) -> Ref Effvar) -> EffRow -> EffRow -> EffRow
joinRows _ (EffRow [] None) right = right
joinRows _ left (EffRow [] None) = left
joinRows makeJoin left right = collectRows makeJoin [left, right]

-- Captures prepend performed rows in constant time and finalize once. Flatten
-- the whole collection with one visited set, including shared row DAGs.
export
collectRows : (List (Ref Effvar) -> Ref Effvar) -> List EffRow -> EffRow
collectRows makeJoin rows =
  let (atoms, cells) = rowFlatGo rows (Seen Map.empty Map.empty) [] []
  match cells
    [] => EffRow atoms None
    [cell] => EffRow atoms (Some cell)
    cells => EffRow atoms (Some (makeJoin cells))

export
effvarId : Ref Effvar -> Int
effvarId cell = match !cell
  EUnbound id _ => id
  ELink id _ => id
  EJoin id _ _ => id
  ESummary id _ _ => id

-- Identity belongs to the cell, not its current contents. Links retain it so
-- a shared labelled suffix is visited once even after inference solves it.
export
linkRow : Ref Effvar -> EffRow -> Unit
linkRow cell row = match !cell
  ESummary _ _ _ => panic "effect summary mutated by ordinary row unification"
  _ => cell := ELink (effvarId cell) row

export
solveSummaryCell : Int -> Ref Effvar -> EffRow -> Unit
solveSummaryCell owner cell row = match !cell
  ESummary id _ actualOwner if owner == actualOwner => cell := ELink id row
  _ => panic "effect summary solved outside its owning scope"

export
rowHasSummary : EffRow -> Bool
rowHasSummary row = hasSummaryRows [row] Map.empty

hasSummaryRows : List EffRow -> Map Int Unit -> Bool
hasSummaryRows [] _ = False
hasSummaryRows ((EffRow _ None) :: rest) seen = hasSummaryRows rest seen
hasSummaryRows ((EffRow _ (Some cell)) :: rest) seen = match !cell
  ESummary _ _ _ => True
  EUnbound _ _ => hasSummaryRows rest seen
  ELink id row =>
    if has id seen then
      hasSummaryRows rest seen
    else
      hasSummaryRows (row :: rest) (insert id () seen)
  EJoin id _ members =>
    if has id seen then
      hasSummaryRows rest seen
    else
      hasSummaryRows (pushMembers members rest) (insert id () seen)

export
isJoinCell : Ref Effvar -> Bool
isJoinCell cell = match !cell
  EJoin _ _ _ => True
  _ => False

-- A row that ends closed or at one unsolved variable is its own flattening;
-- `rowFlatGo` is for a tail that leads on, through a link or a join.  Each
-- clause counts the one row it visits, as `rowFlatGo` counts each of its own.
export
rowFlat : EffRow -> (List Atom, List (Ref Effvar))
rowFlat (EffRow [] None) =
  opBump ()
  flatOfPure
rowFlat (EffRow labels None) =
  opBump ()
  (labels, [])
rowFlat (row@(EffRow labels (Some cell))) = match !cell
  EUnbound _ _ =>
    opBump ()
    (labels, [cell])
  ESummary _ _ _ =>
    opBump ()
    (labels, [cell])
  _ => rowFlatGo [row] (Seen Map.empty Map.empty) [] []

-- The flattening of the pure row, which most rows are: one pair for them all.
flatOfPure : (List Atom, List (Ref Effvar))
flatOfPure = ([], [])

export
rowFlatMembers : List Atom ->
  List (Ref Effvar) ->
  (List Atom, List (Ref Effvar))
rowFlatMembers labels members =
  rowFlatGo
    (EffRow labels None :: pushMembers members [])
    (Seen Map.empty Map.empty)
    []
    []

-- A row tail is a DAG: joins deliberately share member cells.  Traversing a
-- shared join once per incoming edge is exponential for a diamond-shaped row.
-- IDs are allocated from one request-owned supply and survive solving/linking.
-- Sharing applies to label-bearing links as well as joins: visiting a common
-- N-label suffix for each of M incoming edges would otherwise cost O(M*N).
data Seen = Seen (Map Int Unit) (Map Int Unit)

seenUnbound : Int -> Seen -> Bool
seenUnbound id (Seen unbounds _) = has id unbounds

seenJoin : Int -> Seen -> Bool
seenJoin id (Seen _ joins) = has id joins

markUnbound : Int -> Seen -> Seen
markUnbound id (Seen unbounds joins) = Seen (insert id () unbounds) joins

markJoin : Int -> Seen -> Seen
markJoin id (Seen unbounds joins) = Seen unbounds (insert id () joins)

-- `pending` is a stack.  Reverse first so a join's members still visit left to
-- right, which retains the old first-occurrence order for its live tail cells.
pushMembers : List (Ref Effvar) -> List EffRow -> List EffRow
pushMembers members pending = pushMembersRev (reverseL members) pending

pushMembersRev : List (Ref Effvar) -> List EffRow -> List EffRow
pushMembersRev members pending =
  fold (acc member => EffRow [] (Some member) :: acc) pending members

addLabels : List Atom -> List (List Atom) -> List (List Atom)
addLabels [] chunks = chunks
addLabels labels chunks = labels :: chunks

-- The chunks are accumulated in reverse visitation order.  Prepending each
-- original chunk restores exact left-to-right atom input without any repeated
-- list append; atomsUnion normalises just once at the end.
flattenChunks : List (List Atom) -> List Atom -> List Atom
flattenChunks chunks acc =
  fold (rest chunk => prependChunk chunk rest) acc chunks

prependChunk : List Atom -> List Atom -> List Atom
prependChunk chunk acc = fold (rest atom => atom :: rest) acc (reverseL chunk)

rowFlatGo : List EffRow ->
  Seen ->
  List (List Atom) ->
  List (Ref Effvar) ->
  (List Atom, List (Ref Effvar))
rowFlatGo [] _ chunks cells = (finishChunks chunks, reverseL cells)
rowFlatGo ((EffRow labels tail) :: pending) seen chunks cells =
  opBump ()
  let chunks2 = addLabels labels chunks
  match tail
    None => rowFlatGo pending seen chunks2 cells
    Some cell => match !cell
      EUnbound id _ =>
        if seenUnbound id seen then
          rowFlatGo pending seen chunks2 cells
        else
          rowFlatGo pending (markUnbound id seen) chunks2 (cell :: cells)
      ESummary id _ _ =>
        if seenUnbound id seen then
          rowFlatGo pending seen chunks2 cells
        else
          rowFlatGo pending (markUnbound id seen) chunks2 (cell :: cells)
      ELink id row =>
        if seenJoin id seen then
          rowFlatGo pending seen chunks2 cells
        else
          rowFlatGo
            (compressLink cell row :: pending)
            (markJoin id seen)
            chunks2
            cells
      EJoin id _ members =>
        if seenJoin id seen then
          rowFlatGo pending seen chunks2 cells
        else
          rowFlatGo
            (pushMembers members pending)
            (markJoin id seen)
            chunks2
            cells

finishChunks : List (List Atom) -> List Atom
finishChunks [] = []
finishChunks [labels] = labels
finishChunks chunks = atomsUnion [] (flattenChunks chunks [])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" false) (mem "GrantShape" true) (mem "authJoin" false) (mem "authJoinOnto" false) (mem "authSub" false) (mem "authDomainTop" false) (mem "authvarDefaultName" false) (mem "authvarName" false) (mem "authGrantShape" false) (mem "authIsTop" false) (mem "authNorm" false) (mem "renderAuthorityWith" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "has" false) (mem "insert" false))))
(DUse false (UseAlias ("map") "Map"))
(DData Public "EffLabel" () ((variant "EffLabel" (ConPos (TyCon "String") (TyCon "TyConOrigin")))) ())
(DData Public "Atom" () ((variant "Atom" (ConPos (TyCon "EffLabel") (TyCon "Authority")))) ())
(DTypeSig true "effLabelName" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "effLabelName" ((PCon "EffLabel" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "effLabelOrigin" (TyFun (TyCon "EffLabel") (TyCon "TyConOrigin")))
(DFunDef false "effLabelOrigin" ((PCon "EffLabel" PWild (PVar "o"))) (EVar "o"))
(DTypeSig true "originPhrase" (TyFun (TyCon "TyConOrigin") (TyCon "String")))
(DFunDef false "originPhrase" ((PCon "OriginModule" (PLit (LString "core")))) (ELit (LString "the prelude")))
(DFunDef false "originPhrase" ((PCon "OriginModule" (PLit (LString "__user__")))) (ELit (LString "this program")))
(DFunDef false "originPhrase" ((PCon "OriginModule" (PVar "m"))) (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "originPhrase" ((PCon "OriginBuiltin")) (ELit (LString "the language itself")))
(DFunDef false "originPhrase" ((PCon "OriginUnresolved")) (ELit (LString "an unknown module")))
(DTypeSig true "originPhraseIn" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "String"))))
(DFunDef false "originPhraseIn" ((PVar "here") (PCon "OriginModule" (PVar "m"))) (EIf (EBinOp "==" (EVar "m") (EVar "here")) (ELit (LString "this program")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "originPhraseIn" (PWild (PVar "origin")) (EApp (EVar "originPhrase") (EVar "origin")))
(DTypeSig true "labelKey" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "labelKey" ((PCon "EffLabel" (PVar "n") (PVar "o"))) (EMatch (EVar "o") (arm (PCon "OriginModule" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (arm PWild () (EVar "n"))))
(DTypeSig true "builtinLabel" (TyFun (TyCon "String") (TyCon "EffLabel")))
(DFunDef false "builtinLabel" ((PVar "n")) (EApp (EApp (EVar "EffLabel") (EVar "n")) (EVar "OriginBuiltin")))
(DTypeSig true "atomLabel" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "atomLabel" ((PCon "Atom" (PVar "l") PWild)) (EApp (EVar "effLabelName") (EVar "l")))
(DTypeSig true "atomLabelOf" (TyFun (TyCon "Atom") (TyCon "EffLabel")))
(DFunDef false "atomLabelOf" ((PCon "Atom" (PVar "l") PWild)) (EVar "l"))
(DTypeSig true "atomKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "atomKey" ((PCon "Atom" (PVar "l") PWild)) (EApp (EVar "labelKey") (EVar "l")))
(DTypeSig true "atomAuth" (TyFun (TyCon "Atom") (TyCon "Authority")))
(DFunDef false "atomAuth" ((PCon "Atom" PWild (PVar "a"))) (EVar "a"))
(DTypeSig true "runtimeBoundLabels" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "runtimeBoundLabels" () (EListLit (ELit (LString "FileRead")) (ELit (LString "FileWrite")) (ELit (LString "Exec")) (ELit (LString "Net"))))
(DTypeSig true "rowFileBounds" (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rowFileBounds" ((PVar "row")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "atom")) (EIf (EApp (EVar "narrowFileAtom") (EVar "atom")) (EListLit (ETuple (EApp (EVar "atomLabel") (EVar "atom")) (EMatch (EApp (EVar "authGrantShape") (EApp (EVar "atomAuth") (EVar "atom"))) (arm (PCon "GrantParts" (PAs "elems" (PCons PWild PWild)) PWild) () (EVar "elems")) (arm PWild () (EListLit (ELit (LString ""))))))) (EListLit)))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig true "narrowFileAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "narrowFileAtom" ((PVar "atom")) (EMatch (EApp (EVar "atomLabelOf") (EVar "atom")) (arm (PCon "EffLabel" (PVar "label") (PCon "OriginBuiltin")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "label")) (EVar "runtimeBoundLabels")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom")))))) (arm PWild () (EVar "False"))))
(DTypeSig true "atomBuiltin" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "Atom"))))
(DFunDef false "atomBuiltin" ((PVar "n") (PVar "p")) (EApp (EApp (EVar "Atom") (EApp (EVar "builtinLabel") (EVar "n"))) (EApp (EVar "AConst") (EVar "p"))))
(DTypeSig true "atomWith" (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyCon "Atom"))))
(DFunDef false "atomWith" ((PVar "l") (PVar "p")) (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AConst") (EVar "p"))))
(DTypeSig false "sortKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "sortKey" ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomKey") (EVar "a")))) (ELit (LString ""))))
(DTypeSig true "renderAtom" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "renderAtom" ((PVar "a")) (EApp (EApp (EVar "renderAtomWith") (EVar "authvarDefaultName")) (EVar "a")))
(DTypeSig false "renderAtomWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "renderAtomWith" ((PVar "name") (PVar "a")) (EApp (EApp (EApp (EVar "labelledAtom") (EVar "name")) (EApp (EVar "atomLabel") (EVar "a"))) (EVar "a")))
(DTypeSig false "labelledAtom" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Atom") (TyCon "String")))))
(DFunDef false "labelledAtom" ((PVar "name") (PVar "label") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "a"))) (arm (PCon "AJoin" (PList)) () (EBinOp "++" (EVar "label") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EApp (EVar "AJoin") (EListLit))))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EVar "label") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "m"))))) (EVar "ms")))) (arm (PVar "q") () (EBinOp "++" (EVar "label") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "q"))))))
(DData Public "RowEntry" () ((variant "RowEntry" (ConNamed (field "reLabel" (TyCon "String")) (field "reText" (TyCon "String"))))) ())
(DTypeSig true "entriesText" (TyFun (TyApp (TyCon "List") (TyCon "RowEntry")) (TyCon "String")))
(DFunDef false "entriesText" ((PVar "entries")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reText"))) (EVar "entries"))))
(DTypeSig false "atomEntries" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyTuple (TyCon "Atom") (TyCon "RowEntry"))))))
(DFunDef false "atomEntries" ((PVar "name") (PVar "atoms")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "before") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "spelling") (EApp (EVar "atomLabel") (EVar "a"))) (DoLet false false (PVar "after") (EMatch (EVar "rest") (arm (PCons (PVar "next") PWild) () (EApp (EVar "atomLabel") (EVar "next"))) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "isShared") (EBinOp "||" (EBinOp "==" (EVar "spelling") (EVar "before")) (EBinOp "==" (EVar "spelling") (EVar "after")))) (DoLet false false (PVar "label") (EIf (EVar "isShared") (EApp (EVar "moduleLabel") (EApp (EVar "atomLabelOf") (EVar "a"))) (EVar "spelling"))) (DoLet false false (PVar "entry") (ERecordCreate "RowEntry" ((fa "reLabel" (EVar "label")) (fa "reText" (EApp (EApp (EApp (EVar "labelledAtom") (EVar "name")) (EVar "label")) (EVar "a")))))) (DoExpr (EBinOp "::" (ETuple (EVar "a") (EVar "entry")) (EApp (EApp (EVar "go") (EVar "spelling")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "atoms"))))
(DTypeSig false "moduleLabel" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "moduleLabel" ((PCon "EffLabel" (PVar "n") (PCon "OriginModule" (PLit (LString "__user__"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "this program's ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DFunDef false "moduleLabel" ((PCon "EffLabel" (PVar "n") (PCon "OriginModule" (PVar "m")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DFunDef false "moduleLabel" ((PCon "EffLabel" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "renderAtoms" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "renderAtoms" ((PVar "atoms")) (EApp (EApp (EVar "renderAtomsWith") (EVar "authvarDefaultName")) (EVar "atoms")))
(DTypeSig true "atomsAsWritten" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "atomsAsWritten" ((PVar "atoms")) (EApp (EApp (EVar "map") (EVar "atomAsWritten")) (EVar "atoms")))
(DTypeSig false "atomAsWritten" (TyFun (TyCon "Atom") (TyCon "Atom")))
(DFunDef false "atomAsWritten" ((PCon "Atom" (PVar "l") (PVar "q"))) (EIf (EApp (EVar "namesUnwritten") (EApp (EVar "authNorm") (EVar "q"))) (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AConst") (EApp (EVar "authDomainTop") (EVar "q")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "Atom") (EVar "l")) (EVar "q")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "namesUnwritten" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "namesUnwritten" ((PCon "AVar" (PVar "cell"))) (EApp (EVar "isNone") (EApp (EVar "authvarName") (EVar "cell"))))
(DFunDef false "namesUnwritten" ((PCon "AJoin" (PVar "ms"))) (EApp (EApp (EVar "anyList") (EVar "namesUnwritten")) (EVar "ms")))
(DFunDef false "namesUnwritten" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "namesUnwritten") (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
(DFunDef false "namesUnwritten" ((PCon "AConst" PWild)) (EVar "False"))
(DTypeSig true "hostLabels" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostLabels" () (EListLit (ELit (LString "Stdout")) (ELit (LString "Stderr")) (ELit (LString "Stdin")) (ELit (LString "Clock")) (ELit (LString "Env")) (ELit (LString "Exec")) (ELit (LString "Rand")) (ELit (LString "FileRead")) (ELit (LString "FileWrite")) (ELit (LString "FileLink")) (ELit (LString "Net")) (ELit (LString "Signal"))))
(DTypeSig true "rowEntriesListed" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "RowEntry"))))
(DFunDef false "rowEntriesListed" ((PVar "atoms")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "atomEntries") (EVar "authvarDefaultName")) (EApp (EVar "atomsNorm") (EVar "atoms")))))
(DTypeSig true "rowEntries" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "RowEntry"))))
(DFunDef false "rowEntries" ((PVar "atoms")) (EApp (EApp (EVar "rowEntriesWith") (EVar "authvarDefaultName")) (EVar "atoms")))
(DTypeSig true "renderAtomsWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "renderAtomsWith" ((PVar "name") (PVar "atoms")) (EApp (EVar "entriesText") (EApp (EApp (EVar "rowEntriesWith") (EVar "name")) (EVar "atoms"))))
(DTypeSig false "rowEntriesWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "RowEntry")))))
(DFunDef false "rowEntriesWith" ((PVar "name") (PVar "atoms")) (EBlock (DoLet false false (PVar "normal") (EApp (EVar "atomsNorm") (EVar "atoms"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "atomEntries") (EVar "name")) (EVar "normal"))) (DoLet false false (PVar "every") (EApp (EVar "listLen") (EVar "hostLabels"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "normal")) (EVar "every")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "wholeHostAtom")) (EVar "normal"))) (EVar "every"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "wholeHostAtom") (EApp (EVar "fst") (EVar "t")))))) (EVar "entries"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp "<" (EApp (EVar "atomKey") (EApp (EVar "fst") (EVar "t"))) (ELit (LString "IO"))))) (EVar "rest"))) (EListLit (ERecordCreate "RowEntry" ((fa "reLabel" (ELit (LString "IO"))) (fa "reText" (ELit (LString "IO"))))))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp ">=" (EApp (EVar "atomKey") (EApp (EVar "fst") (EVar "t"))) (ELit (LString "IO"))))) (EVar "rest")))))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "entries"))))))
(DTypeSig false "wholeHostAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "wholeHostAtom" ((PVar "atom")) (EMatch (EApp (EVar "atomLabelOf") (EVar "atom")) (arm (PCon "EffLabel" (PVar "label") (PCon "OriginBuiltin")) () (EBinOp "&&" (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "label")))) (EVar "hostLabels")))) (arm PWild () (EVar "False"))))
(DTypeSig false "atomInsert" (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomInsert" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "atomInsert" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "stringCompare") (EApp (EVar "sortKey") (EVar "x"))) (EApp (EVar "sortKey") (EVar "y"))) (arm (PCon "Lt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm (PCon "Eq") () (EBinOp "::" (EApp (EApp (EVar "Atom") (EApp (EVar "atomLabelOf") (EVar "y"))) (EApp (EApp (EVar "authJoin") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (EVar "ys"))) (arm (PCon "Gt") () (EBinOp "::" (EVar "y") (EApp (EApp (EVar "atomInsert") (EVar "x")) (EVar "ys"))))))
(DTypeSig true "atomsNorm" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "atomsNorm" ((PList)) (EListLit))
(DFunDef false "atomsNorm" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "atomsNorm" ((PList (PVar "x") (PVar "y"))) (EApp (EApp (EVar "atomInsert") (EVar "y")) (EListLit (EVar "x"))))
(DFunDef false "atomsNorm" ((PList (PVar "x") (PVar "y") (PVar "z"))) (EApp (EApp (EVar "atomInsert") (EVar "z")) (EApp (EApp (EVar "atomInsert") (EVar "y")) (EListLit (EVar "x")))))
(DFunDef false "atomsNorm" ((PVar "xs")) (EApp (EVar "atomsFromIndex") (EApp (EApp (EVar "atomIndex") (EVar "xs")) (EVar "omEmpty"))))
(DTypeSig false "atomIndex" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Gathered")) (TyApp (TyCon "OrdMap") (TyCon "Gathered")))))
(DFunDef false "atomIndex" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "atomIndex" ((PCons (PVar "x") (PVar "xs")) (PVar "m")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "sortKey") (EVar "x"))) (DoLet false false (PVar "next") (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "None") () (EApp (EApp (EVar "Gathered") (EApp (EVar "atomLabelOf") (EVar "x"))) (EListLit (EApp (EVar "atomAuth") (EVar "x"))))) (arm (PCon "Some" (PCon "Gathered" (PVar "label") (PVar "auths"))) () (EApp (EApp (EVar "Gathered") (EVar "label")) (EBinOp "::" (EApp (EVar "atomAuth") (EVar "x")) (EVar "auths")))))) (DoExpr (EApp (EApp (EVar "atomIndex") (EVar "xs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "next")) (EVar "m"))))))
(DData Private "Gathered" () ((variant "Gathered" (ConPos (TyCon "EffLabel") (TyApp (TyCon "List") (TyCon "Authority"))))) ())
(DTypeSig false "joinGathered" (TyFun (TyCon "Gathered") (TyCon "Atom")))
(DFunDef false "joinGathered" ((PCon "Gathered" (PVar "label") (PList (PVar "auth")))) (EApp (EApp (EVar "Atom") (EVar "label")) (EVar "auth")))
(DFunDef false "joinGathered" ((PCon "Gathered" (PVar "label") (PVar "auths"))) (EApp (EApp (EVar "Atom") (EVar "label")) (EApp (EVar "authJoinOnto") (EVar "auths"))))
(DTypeSig false "atomIndexFirst" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Atom")) (TyApp (TyCon "OrdMap") (TyCon "Atom")))))
(DFunDef false "atomIndexFirst" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "atomIndexFirst" ((PCons (PVar "x") (PVar "xs")) (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "sortKey") (EVar "x"))) (EVar "m")) (arm (PCon "None") () (EApp (EApp (EVar "atomIndexFirst") (EVar "xs")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "sortKey") (EVar "x"))) (EVar "x")) (EVar "m")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "atomIndexFirst") (EVar "xs")) (EVar "m")))))
(DTypeSig false "atomsFromIndex" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Gathered")) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "atomsFromIndex" ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "kv")) (EApp (EVar "joinGathered") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EVar "entries") (EVar "m"))))
(DTypeSig true "atomsUnion" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsUnion" ((PVar "a") (PVar "b")) (EApp (EVar "atomsNorm") (EBinOp "++" (EVar "a") (EVar "b"))))
(DTypeSig true "atomsDiff" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsDiff" ((PList) PWild) (EListLit))
(DFunDef false "atomsDiff" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "atomsDiff" ((PList (PVar "x")) (PVar "ys")) (EApp (EApp (EVar "atomsDiffOne") (EVar "x")) (EVar "ys")))
(DFunDef false "atomsDiff" ((PList (PVar "x") (PVar "y")) (PVar "ys")) (EBinOp "++" (EApp (EApp (EVar "atomsDiffOne") (EVar "x")) (EVar "ys")) (EApp (EApp (EVar "atomsDiffOne") (EVar "y")) (EVar "ys"))))
(DFunDef false "atomsDiff" ((PVar "xs") (PList (PVar "y"))) (EApp (EApp (EVar "atomsDiffOneAgainst") (EVar "xs")) (EVar "y")))
(DFunDef false "atomsDiff" ((PVar "xs") (PVar "ys")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EApp (EApp (EVar "atomIndexFirst") (EVar "ys")) (EVar "omEmpty"))) (EListLit))))
(DTypeSig false "atomsDiffOne" (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsDiffOne" ((PVar "x") (PVar "ys")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "ys")) (arm (PCon "None") () (EListLit (EVar "x"))) (arm (PCon "Some" (PVar "y")) () (EIf (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y"))) (EListLit) (EListLit (EVar "x"))))))
(DTypeSig false "atomsDiffOneAgainst" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsDiffOneAgainst" ((PVar "xs") (PVar "y")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "atomsDiffOneAgainstGo") (EVar "xs")) (EVar "y")) (EListLit))))
(DTypeSig false "atomsDiffOneAgainstGo" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsDiffOneAgainstGo" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "atomsDiffOneAgainstGo" ((PCons (PVar "x") (PVar "xs")) (PVar "y") (PVar "acc")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "atomKey") (EVar "x")) (EApp (EVar "atomKey") (EVar "y"))) (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (EApp (EApp (EApp (EVar "atomsDiffOneAgainstGo") (EVar "xs")) (EVar "y")) (EVar "acc")) (EApp (EApp (EApp (EVar "atomsDiffOneAgainstGo") (EVar "xs")) (EVar "y")) (EBinOp "::" (EVar "x") (EVar "acc")))))
(DTypeSig false "atomsDiffIndexed" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsDiffIndexed" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "atomsDiffIndexed" ((PCons (PVar "x") (PVar "xs")) (PVar "index") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "sortKey") (EVar "x"))) (EVar "index")) (arm (PCon "Some" (PVar "y")) () (EIf (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y"))) (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EVar "index")) (EVar "acc")) (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EVar "index")) (EBinOp "::" (EVar "x") (EVar "acc"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EVar "index")) (EBinOp "::" (EVar "x") (EVar "acc"))))))
(DTypeSig true "findAtom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyCon "Atom")))))
(DFunDef false "findAtom" ((PVar "k") (PVar "atoms")) (EApp (EApp (EVar "find") (ELam ((PVar "y")) (EBinOp "==" (EVar "k") (EApp (EVar "atomKey") (EVar "y"))))) (EVar "atoms")))
(DData Public "EffRow" () ((variant "EffRow" (ConPos (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Effvar")))))) ())
(DTypeSig true "pureRow" (TyCon "EffRow"))
(DFunDef false "pureRow" () (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None")))
(DData Public "Effvar" () ((variant "EUnbound" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "ELink" (ConPos (TyCon "Int") (TyCon "EffRow"))) (variant "EJoin" (ConPos (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (variant "ESummary" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig true "effrowNorm" (TyFun (TyCon "EffRow") (TyCon "EffRow")))
(DFunDef false "effrowNorm" ((PAs "row" (PCon "EffRow" PWild (PCon "None")))) (EVar "row"))
(DFunDef false "effrowNorm" ((PAs "row" (PCon "EffRow" PWild (PCon "Some" (PVar "cell"))))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" PWild PWild) () (EVar "row")) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "row")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "labels") (PVar "members")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EMatch (EVar "members") (arm (PList) () (EApp (EApp (EVar "EffRow") (EVar "labels")) (EVar "None"))) (arm (PList (PVar "member")) () (EApp (EApp (EVar "EffRow") (EVar "labels")) (EApp (EVar "Some") (EVar "member")))) (arm PWild () (EApp (EApp (EVar "EffRow") (EVar "labels")) (EApp (EVar "Some") (EApp (EVar "rowRepresentative") (EVar "cell")))))))))))
(DTypeSig false "rowRepresentative" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))
(DFunDef false "rowRepresentative" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ELink" PWild (PCon "EffRow" PWild (PCon "Some" (PVar "next")))) () (EApp (EVar "rowRepresentative") (EVar "next"))) (arm PWild () (EVar "cell"))))
(DTypeSig false "compressLink" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "EffRow"))))
(DFunDef false "compressLink" ((PVar "cell") (PAs "row" (PCon "EffRow" (PList) (PCon "Some" (PVar "next"))))) (EMatch (EUnOp "!" (EVar "next")) (arm (PCon "ELink" PWild (PAs "nextRow" (PCon "EffRow" (PList) PWild))) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "compressLink") (EVar "next")) (EVar "nextRow"))) (DoExpr (EApp (EApp (EVar "linkRow") (EVar "cell")) (EVar "target"))) (DoExpr (EVar "target")))) (arm PWild () (EVar "row"))))
(DFunDef false "compressLink" (PWild (PVar "row")) (EVar "row"))
(DTypeSig true "effrowLabels" (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "effrowLabels" ((PVar "r")) (EMatch (EApp (EVar "effrowNorm") (EVar "r")) (arm (PCon "EffRow" (PVar "labels") PWild) () (EVar "labels"))))
(DTypeSig true "joinRows" (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "EffRow")))))
(DFunDef false "joinRows" (PWild (PCon "EffRow" (PList) (PCon "None")) (PVar "right")) (EVar "right"))
(DFunDef false "joinRows" (PWild (PVar "left") (PCon "EffRow" (PList) (PCon "None"))) (EVar "left"))
(DFunDef false "joinRows" ((PVar "makeJoin") (PVar "left") (PVar "right")) (EApp (EApp (EVar "collectRows") (EVar "makeJoin")) (EListLit (EVar "left") (EVar "right"))))
(DTypeSig true "collectRows" (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectRows" ((PVar "makeJoin") (PVar "rows")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "rows")) (EApp (EApp (EVar "Seen") (EVar "Map.empty")) (EVar "Map.empty"))) (EListLit)) (EListLit))) (DoExpr (EMatch (EVar "cells") (arm (PList) () (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EVar "None"))) (arm (PList (PVar "cell")) () (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EVar "cell")))) (arm (PVar "cells") () (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EApp (EVar "makeJoin") (EVar "cells")))))))))
(DTypeSig true "effvarId" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Int")))
(DFunDef false "effvarId" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EVar "id")) (arm (PCon "ELink" (PVar "id") PWild) () (EVar "id")) (arm (PCon "EJoin" (PVar "id") PWild PWild) () (EVar "id")) (arm (PCon "ESummary" (PVar "id") PWild PWild) () (EVar "id"))))
(DTypeSig true "linkRow" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "linkRow" ((PVar "cell") (PVar "row")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" PWild PWild PWild) () (EApp (EVar "panic") (ELit (LString "effect summary mutated by ordinary row unification")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ELink") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "row"))))))
(DTypeSig true "solveSummaryCell" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "solveSummaryCell" ((PVar "owner") (PVar "cell") (PVar "row")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" (PVar "id") PWild (PVar "actualOwner")) ((GBool (EBinOp "==" (EVar "owner") (EVar "actualOwner")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ELink") (EVar "id")) (EVar "row")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "effect summary solved outside its owning scope"))))))
(DTypeSig true "rowHasSummary" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowHasSummary" ((PVar "row")) (EApp (EApp (EVar "hasSummaryRows") (EListLit (EVar "row"))) (EVar "Map.empty")))
(DTypeSig false "hasSummaryRows" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "hasSummaryRows" ((PList) PWild) (EVar "False"))
(DFunDef false "hasSummaryRows" ((PCons (PCon "EffRow" PWild (PCon "None")) (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen")))
(DFunDef false "hasSummaryRows" ((PCons (PCon "EffRow" PWild (PCon "Some" (PVar "cell"))) (PVar "rest")) (PVar "seen")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "True")) (arm (PCon "EUnbound" PWild PWild) () (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen"))) (arm (PCon "ELink" (PVar "id") (PVar "row")) () (EIf (EApp (EApp (EVar "has") (EVar "id")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EBinOp "::" (EVar "row") (EVar "rest"))) (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "seen"))))) (arm (PCon "EJoin" (PVar "id") PWild (PVar "members")) () (EIf (EApp (EApp (EVar "has") (EVar "id")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EApp (EApp (EVar "pushMembers") (EVar "members")) (EVar "rest"))) (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "seen")))))))
(DTypeSig true "isJoinCell" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")))
(DFunDef false "isJoinCell" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EJoin" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "rowFlat" (TyFun (TyCon "EffRow") (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "rowFlat" ((PCon "EffRow" (PList) (PCon "None"))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EVar "flatOfPure"))))
(DFunDef false "rowFlat" ((PCon "EffRow" (PVar "labels") (PCon "None"))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (ETuple (EVar "labels") (EListLit)))))
(DFunDef false "rowFlat" ((PAs "row" (PCon "EffRow" (PVar "labels") (PCon "Some" (PVar "cell"))))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" PWild PWild) () (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (ETuple (EVar "labels") (EListLit (EVar "cell")))))) (arm (PCon "ESummary" PWild PWild PWild) () (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (ETuple (EVar "labels") (EListLit (EVar "cell")))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EListLit (EVar "row"))) (EApp (EApp (EVar "Seen") (EVar "Map.empty")) (EVar "Map.empty"))) (EListLit)) (EListLit)))))
(DTypeSig false "flatOfPure" (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "flatOfPure" () (ETuple (EListLit) (EListLit)))
(DTypeSig true "rowFlatMembers" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "rowFlatMembers" ((PVar "labels") (PVar "members")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EBinOp "::" (EApp (EApp (EVar "EffRow") (EVar "labels")) (EVar "None")) (EApp (EApp (EVar "pushMembers") (EVar "members")) (EListLit)))) (EApp (EApp (EVar "Seen") (EVar "Map.empty")) (EVar "Map.empty"))) (EListLit)) (EListLit)))
(DData Private "Seen" () ((variant "Seen" (ConPos (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) ())
(DTypeSig false "seenUnbound" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Bool"))))
(DFunDef false "seenUnbound" ((PVar "id") (PCon "Seen" (PVar "unbounds") PWild)) (EApp (EApp (EVar "has") (EVar "id")) (EVar "unbounds")))
(DTypeSig false "seenJoin" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Bool"))))
(DFunDef false "seenJoin" ((PVar "id") (PCon "Seen" PWild (PVar "joins"))) (EApp (EApp (EVar "has") (EVar "id")) (EVar "joins")))
(DTypeSig false "markUnbound" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Seen"))))
(DFunDef false "markUnbound" ((PVar "id") (PCon "Seen" (PVar "unbounds") (PVar "joins"))) (EApp (EApp (EVar "Seen") (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "unbounds"))) (EVar "joins")))
(DTypeSig false "markJoin" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Seen"))))
(DFunDef false "markJoin" ((PVar "id") (PCon "Seen" (PVar "unbounds") (PVar "joins"))) (EApp (EApp (EVar "Seen") (EVar "unbounds")) (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "joins"))))
(DTypeSig false "pushMembers" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "pushMembers" ((PVar "members") (PVar "pending")) (EApp (EApp (EVar "pushMembersRev") (EApp (EVar "reverseL") (EVar "members"))) (EVar "pending")))
(DTypeSig false "pushMembersRev" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "pushMembersRev" ((PVar "members") (PVar "pending")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "member")) (EBinOp "::" (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "member"))) (EVar "acc")))) (EVar "pending")) (EVar "members")))
(DTypeSig false "addLabels" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "addLabels" ((PList) (PVar "chunks")) (EVar "chunks"))
(DFunDef false "addLabels" ((PVar "labels") (PVar "chunks")) (EBinOp "::" (EVar "labels") (EVar "chunks")))
(DTypeSig false "flattenChunks" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "flattenChunks" ((PVar "chunks") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "rest") (PVar "chunk")) (EApp (EApp (EVar "prependChunk") (EVar "chunk")) (EVar "rest")))) (EVar "acc")) (EVar "chunks")))
(DTypeSig false "prependChunk" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "prependChunk" ((PVar "chunk") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "rest") (PVar "atom")) (EBinOp "::" (EVar "atom") (EVar "rest")))) (EVar "acc")) (EApp (EVar "reverseL") (EVar "chunk"))))
(DTypeSig false "rowFlatGo" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyCon "Seen") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))))
(DFunDef false "rowFlatGo" ((PList) PWild (PVar "chunks") (PVar "cells")) (ETuple (EApp (EVar "finishChunks") (EVar "chunks")) (EApp (EVar "reverseL") (EVar "cells"))))
(DFunDef false "rowFlatGo" ((PCons (PCon "EffRow" (PVar "labels") (PVar "tail")) (PVar "pending")) (PVar "seen") (PVar "chunks") (PVar "cells")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoLet false false (PVar "chunks2") (EApp (EApp (EVar "addLabels") (EVar "labels")) (EVar "chunks"))) (DoExpr (EMatch (EVar "tail") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells"))) (arm (PCon "Some" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "seenUnbound") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EApp (EApp (EVar "markUnbound") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EBinOp "::" (EVar "cell") (EVar "cells"))))) (arm (PCon "ESummary" (PVar "id") PWild PWild) () (EIf (EApp (EApp (EVar "seenUnbound") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EApp (EApp (EVar "markUnbound") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EBinOp "::" (EVar "cell") (EVar "cells"))))) (arm (PCon "ELink" (PVar "id") (PVar "row")) () (EIf (EApp (EApp (EVar "seenJoin") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EBinOp "::" (EApp (EApp (EVar "compressLink") (EVar "cell")) (EVar "row")) (EVar "pending"))) (EApp (EApp (EVar "markJoin") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EVar "cells")))) (arm (PCon "EJoin" (PVar "id") PWild (PVar "members")) () (EIf (EApp (EApp (EVar "seenJoin") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EApp (EApp (EVar "pushMembers") (EVar "members")) (EVar "pending"))) (EApp (EApp (EVar "markJoin") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EVar "cells"))))))))))
(DTypeSig false "finishChunks" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "finishChunks" ((PList)) (EListLit))
(DFunDef false "finishChunks" ((PList (PVar "labels"))) (EVar "labels"))
(DFunDef false "finishChunks" ((PVar "chunks")) (EApp (EApp (EVar "atomsUnion") (EListLit)) (EApp (EApp (EVar "flattenChunks") (EVar "chunks")) (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" false) (mem "GrantShape" true) (mem "authJoin" false) (mem "authJoinOnto" false) (mem "authSub" false) (mem "authDomainTop" false) (mem "authvarDefaultName" false) (mem "authvarName" false) (mem "authGrantShape" false) (mem "authIsTop" false) (mem "authNorm" false) (mem "renderAuthorityWith" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "has" false) (mem "insert" false))))
(DUse false (UseAlias ("map") "Map"))
(DData Public "EffLabel" () ((variant "EffLabel" (ConPos (TyCon "String") (TyCon "TyConOrigin")))) ())
(DData Public "Atom" () ((variant "Atom" (ConPos (TyCon "EffLabel") (TyCon "Authority")))) ())
(DTypeSig true "effLabelName" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "effLabelName" ((PCon "EffLabel" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "effLabelOrigin" (TyFun (TyCon "EffLabel") (TyCon "TyConOrigin")))
(DFunDef false "effLabelOrigin" ((PCon "EffLabel" PWild (PVar "o"))) (EVar "o"))
(DTypeSig true "originPhrase" (TyFun (TyCon "TyConOrigin") (TyCon "String")))
(DFunDef false "originPhrase" ((PCon "OriginModule" (PLit (LString "core")))) (ELit (LString "the prelude")))
(DFunDef false "originPhrase" ((PCon "OriginModule" (PLit (LString "__user__")))) (ELit (LString "this program")))
(DFunDef false "originPhrase" ((PCon "OriginModule" (PVar "m"))) (EBinOp "++" (EBinOp "++" (ELit (LString "module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))
(DFunDef false "originPhrase" ((PCon "OriginBuiltin")) (ELit (LString "the language itself")))
(DFunDef false "originPhrase" ((PCon "OriginUnresolved")) (ELit (LString "an unknown module")))
(DTypeSig true "originPhraseIn" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "String"))))
(DFunDef false "originPhraseIn" ((PVar "here") (PCon "OriginModule" (PVar "m"))) (EIf (EBinOp "==" (EVar "m") (EVar "here")) (ELit (LString "this program")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "originPhraseIn" (PWild (PVar "origin")) (EApp (EVar "originPhrase") (EVar "origin")))
(DTypeSig true "labelKey" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "labelKey" ((PCon "EffLabel" (PVar "n") (PVar "o"))) (EMatch (EVar "o") (arm (PCon "OriginModule" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (arm PWild () (EVar "n"))))
(DTypeSig true "builtinLabel" (TyFun (TyCon "String") (TyCon "EffLabel")))
(DFunDef false "builtinLabel" ((PVar "n")) (EApp (EApp (EVar "EffLabel") (EVar "n")) (EVar "OriginBuiltin")))
(DTypeSig true "atomLabel" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "atomLabel" ((PCon "Atom" (PVar "l") PWild)) (EApp (EVar "effLabelName") (EVar "l")))
(DTypeSig true "atomLabelOf" (TyFun (TyCon "Atom") (TyCon "EffLabel")))
(DFunDef false "atomLabelOf" ((PCon "Atom" (PVar "l") PWild)) (EVar "l"))
(DTypeSig true "atomKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "atomKey" ((PCon "Atom" (PVar "l") PWild)) (EApp (EVar "labelKey") (EVar "l")))
(DTypeSig true "atomAuth" (TyFun (TyCon "Atom") (TyCon "Authority")))
(DFunDef false "atomAuth" ((PCon "Atom" PWild (PVar "a"))) (EVar "a"))
(DTypeSig true "runtimeBoundLabels" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "runtimeBoundLabels" () (EListLit (ELit (LString "FileRead")) (ELit (LString "FileWrite")) (ELit (LString "Exec")) (ELit (LString "Net"))))
(DTypeSig true "rowFileBounds" (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rowFileBounds" ((PVar "row")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "atom")) (EIf (EApp (EVar "narrowFileAtom") (EVar "atom")) (EListLit (ETuple (EApp (EVar "atomLabel") (EVar "atom")) (EMatch (EApp (EVar "authGrantShape") (EApp (EVar "atomAuth") (EVar "atom"))) (arm (PCon "GrantParts" (PAs "elems" (PCons PWild PWild)) PWild) () (EVar "elems")) (arm PWild () (EListLit (ELit (LString ""))))))) (EListLit)))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig true "narrowFileAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "narrowFileAtom" ((PVar "atom")) (EMatch (EApp (EVar "atomLabelOf") (EVar "atom")) (arm (PCon "EffLabel" (PVar "label") (PCon "OriginBuiltin")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "label")) (EVar "runtimeBoundLabels")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom")))))) (arm PWild () (EVar "False"))))
(DTypeSig true "atomBuiltin" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "Atom"))))
(DFunDef false "atomBuiltin" ((PVar "n") (PVar "p")) (EApp (EApp (EVar "Atom") (EApp (EVar "builtinLabel") (EVar "n"))) (EApp (EVar "AConst") (EVar "p"))))
(DTypeSig true "atomWith" (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyCon "Atom"))))
(DFunDef false "atomWith" ((PVar "l") (PVar "p")) (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AConst") (EVar "p"))))
(DTypeSig false "sortKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "sortKey" ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomKey") (EVar "a")))) (ELit (LString ""))))
(DTypeSig true "renderAtom" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "renderAtom" ((PVar "a")) (EApp (EApp (EVar "renderAtomWith") (EVar "authvarDefaultName")) (EVar "a")))
(DTypeSig false "renderAtomWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "renderAtomWith" ((PVar "name") (PVar "a")) (EApp (EApp (EApp (EVar "labelledAtom") (EVar "name")) (EApp (EVar "atomLabel") (EVar "a"))) (EVar "a")))
(DTypeSig false "labelledAtom" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Atom") (TyCon "String")))))
(DFunDef false "labelledAtom" ((PVar "name") (PVar "label") (PVar "a")) (EMatch (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "a"))) (arm (PCon "AJoin" (PList)) () (EBinOp "++" (EVar "label") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EApp (EVar "AJoin") (EListLit))))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EVar "label") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "m"))))) (EVar "ms")))) (arm (PVar "q") () (EBinOp "++" (EVar "label") (EApp (EApp (EVar "renderAuthorityWith") (EVar "name")) (EVar "q"))))))
(DData Public "RowEntry" () ((variant "RowEntry" (ConNamed (field "reLabel" (TyCon "String")) (field "reText" (TyCon "String"))))) ())
(DTypeSig true "entriesText" (TyFun (TyApp (TyCon "List") (TyCon "RowEntry")) (TyCon "String")))
(DFunDef false "entriesText" ((PVar "entries")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reText"))) (EVar "entries"))))
(DTypeSig false "atomEntries" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyTuple (TyCon "Atom") (TyCon "RowEntry"))))))
(DFunDef false "atomEntries" ((PVar "name") (PVar "atoms")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "before") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "spelling") (EApp (EVar "atomLabel") (EVar "a"))) (DoLet false false (PVar "after") (EMatch (EVar "rest") (arm (PCons (PVar "next") PWild) () (EApp (EVar "atomLabel") (EVar "next"))) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "isShared") (EBinOp "||" (EBinOp "==" (EVar "spelling") (EVar "before")) (EBinOp "==" (EVar "spelling") (EVar "after")))) (DoLet false false (PVar "label") (EIf (EVar "isShared") (EApp (EVar "moduleLabel") (EApp (EVar "atomLabelOf") (EVar "a"))) (EVar "spelling"))) (DoLet false false (PVar "entry") (ERecordCreate "RowEntry" ((fa "reLabel" (EVar "label")) (fa "reText" (EApp (EApp (EApp (EVar "labelledAtom") (EVar "name")) (EVar "label")) (EVar "a")))))) (DoExpr (EBinOp "::" (ETuple (EVar "a") (EVar "entry")) (EApp (EApp (EVar "go") (EVar "spelling")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "atoms"))))
(DTypeSig false "moduleLabel" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "moduleLabel" ((PCon "EffLabel" (PVar "n") (PCon "OriginModule" (PLit (LString "__user__"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "this program's ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DFunDef false "moduleLabel" ((PCon "EffLabel" (PVar "n") (PCon "OriginModule" (PVar "m")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DFunDef false "moduleLabel" ((PCon "EffLabel" (PVar "n") PWild)) (EVar "n"))
(DTypeSig true "renderAtoms" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "renderAtoms" ((PVar "atoms")) (EApp (EApp (EVar "renderAtomsWith") (EVar "authvarDefaultName")) (EVar "atoms")))
(DTypeSig true "atomsAsWritten" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "atomsAsWritten" ((PVar "atoms")) (EApp (EApp (EMethodRef "map") (EVar "atomAsWritten")) (EVar "atoms")))
(DTypeSig false "atomAsWritten" (TyFun (TyCon "Atom") (TyCon "Atom")))
(DFunDef false "atomAsWritten" ((PCon "Atom" (PVar "l") (PVar "q"))) (EIf (EApp (EVar "namesUnwritten") (EApp (EVar "authNorm") (EVar "q"))) (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AConst") (EApp (EVar "authDomainTop") (EVar "q")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "Atom") (EVar "l")) (EVar "q")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "namesUnwritten" (TyFun (TyCon "Authority") (TyCon "Bool")))
(DFunDef false "namesUnwritten" ((PCon "AVar" (PVar "cell"))) (EApp (EVar "isNone") (EApp (EVar "authvarName") (EVar "cell"))))
(DFunDef false "namesUnwritten" ((PCon "AJoin" (PVar "ms"))) (EApp (EApp (EVar "anyList") (EVar "namesUnwritten")) (EVar "ms")))
(DFunDef false "namesUnwritten" ((PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "namesUnwritten") (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
(DFunDef false "namesUnwritten" ((PCon "AConst" PWild)) (EVar "False"))
(DTypeSig true "hostLabels" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostLabels" () (EListLit (ELit (LString "Stdout")) (ELit (LString "Stderr")) (ELit (LString "Stdin")) (ELit (LString "Clock")) (ELit (LString "Env")) (ELit (LString "Exec")) (ELit (LString "Rand")) (ELit (LString "FileRead")) (ELit (LString "FileWrite")) (ELit (LString "FileLink")) (ELit (LString "Net")) (ELit (LString "Signal"))))
(DTypeSig true "rowEntriesListed" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "RowEntry"))))
(DFunDef false "rowEntriesListed" ((PVar "atoms")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "atomEntries") (EVar "authvarDefaultName")) (EApp (EVar "atomsNorm") (EVar "atoms")))))
(DTypeSig true "rowEntries" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "RowEntry"))))
(DFunDef false "rowEntries" ((PVar "atoms")) (EApp (EApp (EVar "rowEntriesWith") (EVar "authvarDefaultName")) (EVar "atoms")))
(DTypeSig true "renderAtomsWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "renderAtomsWith" ((PVar "name") (PVar "atoms")) (EApp (EVar "entriesText") (EApp (EApp (EVar "rowEntriesWith") (EVar "name")) (EVar "atoms"))))
(DTypeSig false "rowEntriesWith" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "RowEntry")))))
(DFunDef false "rowEntriesWith" ((PVar "name") (PVar "atoms")) (EBlock (DoLet false false (PVar "normal") (EApp (EVar "atomsNorm") (EVar "atoms"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "atomEntries") (EVar "name")) (EVar "normal"))) (DoLet false false (PVar "every") (EApp (EVar "listLen") (EVar "hostLabels"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "normal")) (EVar "every")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "wholeHostAtom")) (EVar "normal"))) (EVar "every"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "wholeHostAtom") (EApp (EVar "fst") (EVar "t")))))) (EVar "entries"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp "<" (EApp (EVar "atomKey") (EApp (EVar "fst") (EVar "t"))) (ELit (LString "IO"))))) (EVar "rest"))) (EListLit (ERecordCreate "RowEntry" ((fa "reLabel" (ELit (LString "IO"))) (fa "reText" (ELit (LString "IO"))))))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EBinOp ">=" (EApp (EVar "atomKey") (EApp (EVar "fst") (EVar "t"))) (ELit (LString "IO"))))) (EVar "rest")))))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "entries"))))))
(DTypeSig false "wholeHostAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "wholeHostAtom" ((PVar "atom")) (EMatch (EApp (EVar "atomLabelOf") (EVar "atom")) (arm (PCon "EffLabel" (PVar "label") (PCon "OriginBuiltin")) () (EBinOp "&&" (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "label")))) (EVar "hostLabels")))) (arm PWild () (EVar "False"))))
(DTypeSig false "atomInsert" (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomInsert" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "atomInsert" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "stringCompare") (EApp (EVar "sortKey") (EVar "x"))) (EApp (EVar "sortKey") (EVar "y"))) (arm (PCon "Lt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm (PCon "Eq") () (EBinOp "::" (EApp (EApp (EVar "Atom") (EApp (EVar "atomLabelOf") (EVar "y"))) (EApp (EApp (EVar "authJoin") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (EVar "ys"))) (arm (PCon "Gt") () (EBinOp "::" (EVar "y") (EApp (EApp (EVar "atomInsert") (EVar "x")) (EVar "ys"))))))
(DTypeSig true "atomsNorm" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "atomsNorm" ((PList)) (EListLit))
(DFunDef false "atomsNorm" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "atomsNorm" ((PList (PVar "x") (PVar "y"))) (EApp (EApp (EVar "atomInsert") (EVar "y")) (EListLit (EVar "x"))))
(DFunDef false "atomsNorm" ((PList (PVar "x") (PVar "y") (PVar "z"))) (EApp (EApp (EVar "atomInsert") (EVar "z")) (EApp (EApp (EVar "atomInsert") (EVar "y")) (EListLit (EVar "x")))))
(DFunDef false "atomsNorm" ((PVar "xs")) (EApp (EVar "atomsFromIndex") (EApp (EApp (EVar "atomIndex") (EVar "xs")) (EVar "omEmpty"))))
(DTypeSig false "atomIndex" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Gathered")) (TyApp (TyCon "OrdMap") (TyCon "Gathered")))))
(DFunDef false "atomIndex" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "atomIndex" ((PCons (PVar "x") (PVar "xs")) (PVar "m")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "sortKey") (EVar "x"))) (DoLet false false (PVar "next") (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "None") () (EApp (EApp (EVar "Gathered") (EApp (EVar "atomLabelOf") (EVar "x"))) (EListLit (EApp (EVar "atomAuth") (EVar "x"))))) (arm (PCon "Some" (PCon "Gathered" (PVar "label") (PVar "auths"))) () (EApp (EApp (EVar "Gathered") (EVar "label")) (EBinOp "::" (EApp (EVar "atomAuth") (EVar "x")) (EVar "auths")))))) (DoExpr (EApp (EApp (EVar "atomIndex") (EVar "xs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "next")) (EVar "m"))))))
(DData Private "Gathered" () ((variant "Gathered" (ConPos (TyCon "EffLabel") (TyApp (TyCon "List") (TyCon "Authority"))))) ())
(DTypeSig false "joinGathered" (TyFun (TyCon "Gathered") (TyCon "Atom")))
(DFunDef false "joinGathered" ((PCon "Gathered" (PVar "label") (PList (PVar "auth")))) (EApp (EApp (EVar "Atom") (EVar "label")) (EVar "auth")))
(DFunDef false "joinGathered" ((PCon "Gathered" (PVar "label") (PVar "auths"))) (EApp (EApp (EVar "Atom") (EVar "label")) (EApp (EVar "authJoinOnto") (EVar "auths"))))
(DTypeSig false "atomIndexFirst" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Atom")) (TyApp (TyCon "OrdMap") (TyCon "Atom")))))
(DFunDef false "atomIndexFirst" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "atomIndexFirst" ((PCons (PVar "x") (PVar "xs")) (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "sortKey") (EVar "x"))) (EVar "m")) (arm (PCon "None") () (EApp (EApp (EVar "atomIndexFirst") (EVar "xs")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "sortKey") (EVar "x"))) (EVar "x")) (EVar "m")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "atomIndexFirst") (EVar "xs")) (EVar "m")))))
(DTypeSig false "atomsFromIndex" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Gathered")) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "atomsFromIndex" ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "kv")) (EApp (EVar "joinGathered") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EVar "entries") (EVar "m"))))
(DTypeSig true "atomsUnion" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsUnion" ((PVar "a") (PVar "b")) (EApp (EVar "atomsNorm") (EBinOp "++" (EVar "a") (EVar "b"))))
(DTypeSig true "atomsDiff" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsDiff" ((PList) PWild) (EListLit))
(DFunDef false "atomsDiff" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "atomsDiff" ((PList (PVar "x")) (PVar "ys")) (EApp (EApp (EVar "atomsDiffOne") (EVar "x")) (EVar "ys")))
(DFunDef false "atomsDiff" ((PList (PVar "x") (PVar "y")) (PVar "ys")) (EBinOp "++" (EApp (EApp (EVar "atomsDiffOne") (EVar "x")) (EVar "ys")) (EApp (EApp (EVar "atomsDiffOne") (EVar "y")) (EVar "ys"))))
(DFunDef false "atomsDiff" ((PVar "xs") (PList (PVar "y"))) (EApp (EApp (EVar "atomsDiffOneAgainst") (EVar "xs")) (EVar "y")))
(DFunDef false "atomsDiff" ((PVar "xs") (PVar "ys")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EApp (EApp (EVar "atomIndexFirst") (EVar "ys")) (EVar "omEmpty"))) (EListLit))))
(DTypeSig false "atomsDiffOne" (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsDiffOne" ((PVar "x") (PVar "ys")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "ys")) (arm (PCon "None") () (EListLit (EVar "x"))) (arm (PCon "Some" (PVar "y")) () (EIf (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y"))) (EListLit) (EListLit (EVar "x"))))))
(DTypeSig false "atomsDiffOneAgainst" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsDiffOneAgainst" ((PVar "xs") (PVar "y")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "atomsDiffOneAgainstGo") (EVar "xs")) (EVar "y")) (EListLit))))
(DTypeSig false "atomsDiffOneAgainstGo" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsDiffOneAgainstGo" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "atomsDiffOneAgainstGo" ((PCons (PVar "x") (PVar "xs")) (PVar "y") (PVar "acc")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "atomKey") (EVar "x")) (EApp (EVar "atomKey") (EVar "y"))) (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (EApp (EApp (EApp (EVar "atomsDiffOneAgainstGo") (EVar "xs")) (EVar "y")) (EVar "acc")) (EApp (EApp (EApp (EVar "atomsDiffOneAgainstGo") (EVar "xs")) (EVar "y")) (EBinOp "::" (EVar "x") (EVar "acc")))))
(DTypeSig false "atomsDiffIndexed" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsDiffIndexed" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "atomsDiffIndexed" ((PCons (PVar "x") (PVar "xs")) (PVar "index") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "sortKey") (EVar "x"))) (EMethodRef "index")) (arm (PCon "Some" (PVar "y")) () (EIf (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y"))) (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EMethodRef "index")) (EVar "acc")) (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EMethodRef "index")) (EBinOp "::" (EVar "x") (EVar "acc"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "atomsDiffIndexed") (EVar "xs")) (EMethodRef "index")) (EBinOp "::" (EVar "x") (EVar "acc"))))))
(DTypeSig true "findAtom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyCon "Atom")))))
(DFunDef false "findAtom" ((PVar "k") (PVar "atoms")) (EApp (EApp (EDictApp "find") (ELam ((PVar "y")) (EBinOp "==" (EVar "k") (EApp (EVar "atomKey") (EVar "y"))))) (EVar "atoms")))
(DData Public "EffRow" () ((variant "EffRow" (ConPos (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Effvar")))))) ())
(DTypeSig true "pureRow" (TyCon "EffRow"))
(DFunDef false "pureRow" () (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None")))
(DData Public "Effvar" () ((variant "EUnbound" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "ELink" (ConPos (TyCon "Int") (TyCon "EffRow"))) (variant "EJoin" (ConPos (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (variant "ESummary" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig true "effrowNorm" (TyFun (TyCon "EffRow") (TyCon "EffRow")))
(DFunDef false "effrowNorm" ((PAs "row" (PCon "EffRow" PWild (PCon "None")))) (EVar "row"))
(DFunDef false "effrowNorm" ((PAs "row" (PCon "EffRow" PWild (PCon "Some" (PVar "cell"))))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" PWild PWild) () (EVar "row")) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "row")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "labels") (PVar "members")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EMatch (EVar "members") (arm (PList) () (EApp (EApp (EVar "EffRow") (EVar "labels")) (EVar "None"))) (arm (PList (PVar "member")) () (EApp (EApp (EVar "EffRow") (EVar "labels")) (EApp (EVar "Some") (EVar "member")))) (arm PWild () (EApp (EApp (EVar "EffRow") (EVar "labels")) (EApp (EVar "Some") (EApp (EVar "rowRepresentative") (EVar "cell")))))))))))
(DTypeSig false "rowRepresentative" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))
(DFunDef false "rowRepresentative" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ELink" PWild (PCon "EffRow" PWild (PCon "Some" (PVar "next")))) () (EApp (EVar "rowRepresentative") (EVar "next"))) (arm PWild () (EVar "cell"))))
(DTypeSig false "compressLink" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "EffRow"))))
(DFunDef false "compressLink" ((PVar "cell") (PAs "row" (PCon "EffRow" (PList) (PCon "Some" (PVar "next"))))) (EMatch (EUnOp "!" (EVar "next")) (arm (PCon "ELink" PWild (PAs "nextRow" (PCon "EffRow" (PList) PWild))) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "compressLink") (EVar "next")) (EVar "nextRow"))) (DoExpr (EApp (EApp (EVar "linkRow") (EVar "cell")) (EVar "target"))) (DoExpr (EVar "target")))) (arm PWild () (EVar "row"))))
(DFunDef false "compressLink" (PWild (PVar "row")) (EVar "row"))
(DTypeSig true "effrowLabels" (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "effrowLabels" ((PVar "r")) (EMatch (EApp (EVar "effrowNorm") (EVar "r")) (arm (PCon "EffRow" (PVar "labels") PWild) () (EVar "labels"))))
(DTypeSig true "joinRows" (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "EffRow")))))
(DFunDef false "joinRows" (PWild (PCon "EffRow" (PList) (PCon "None")) (PVar "right")) (EVar "right"))
(DFunDef false "joinRows" (PWild (PVar "left") (PCon "EffRow" (PList) (PCon "None"))) (EVar "left"))
(DFunDef false "joinRows" ((PVar "makeJoin") (PVar "left") (PVar "right")) (EApp (EApp (EVar "collectRows") (EVar "makeJoin")) (EListLit (EVar "left") (EVar "right"))))
(DTypeSig true "collectRows" (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectRows" ((PVar "makeJoin") (PVar "rows")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "rows")) (EApp (EApp (EVar "Seen") (EVar "Map.empty")) (EVar "Map.empty"))) (EListLit)) (EListLit))) (DoExpr (EMatch (EVar "cells") (arm (PList) () (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EVar "None"))) (arm (PList (PVar "cell")) () (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EVar "cell")))) (arm (PVar "cells") () (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EApp (EVar "makeJoin") (EVar "cells")))))))))
(DTypeSig true "effvarId" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Int")))
(DFunDef false "effvarId" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EVar "id")) (arm (PCon "ELink" (PVar "id") PWild) () (EVar "id")) (arm (PCon "EJoin" (PVar "id") PWild PWild) () (EVar "id")) (arm (PCon "ESummary" (PVar "id") PWild PWild) () (EVar "id"))))
(DTypeSig true "linkRow" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "linkRow" ((PVar "cell") (PVar "row")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" PWild PWild PWild) () (EApp (EVar "panic") (ELit (LString "effect summary mutated by ordinary row unification")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ELink") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "row"))))))
(DTypeSig true "solveSummaryCell" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "solveSummaryCell" ((PVar "owner") (PVar "cell") (PVar "row")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" (PVar "id") PWild (PVar "actualOwner")) ((GBool (EBinOp "==" (EVar "owner") (EVar "actualOwner")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ELink") (EVar "id")) (EVar "row")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "effect summary solved outside its owning scope"))))))
(DTypeSig true "rowHasSummary" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowHasSummary" ((PVar "row")) (EApp (EApp (EVar "hasSummaryRows") (EListLit (EVar "row"))) (EVar "Map.empty")))
(DTypeSig false "hasSummaryRows" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "hasSummaryRows" ((PList) PWild) (EVar "False"))
(DFunDef false "hasSummaryRows" ((PCons (PCon "EffRow" PWild (PCon "None")) (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen")))
(DFunDef false "hasSummaryRows" ((PCons (PCon "EffRow" PWild (PCon "Some" (PVar "cell"))) (PVar "rest")) (PVar "seen")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "True")) (arm (PCon "EUnbound" PWild PWild) () (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen"))) (arm (PCon "ELink" (PVar "id") (PVar "row")) () (EIf (EApp (EApp (EVar "has") (EVar "id")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EBinOp "::" (EVar "row") (EVar "rest"))) (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "seen"))))) (arm (PCon "EJoin" (PVar "id") PWild (PVar "members")) () (EIf (EApp (EApp (EVar "has") (EVar "id")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "hasSummaryRows") (EApp (EApp (EVar "pushMembers") (EVar "members")) (EVar "rest"))) (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "seen")))))))
(DTypeSig true "isJoinCell" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")))
(DFunDef false "isJoinCell" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EJoin" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "rowFlat" (TyFun (TyCon "EffRow") (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "rowFlat" ((PCon "EffRow" (PList) (PCon "None"))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EVar "flatOfPure"))))
(DFunDef false "rowFlat" ((PCon "EffRow" (PVar "labels") (PCon "None"))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (ETuple (EVar "labels") (EListLit)))))
(DFunDef false "rowFlat" ((PAs "row" (PCon "EffRow" (PVar "labels") (PCon "Some" (PVar "cell"))))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" PWild PWild) () (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (ETuple (EVar "labels") (EListLit (EVar "cell")))))) (arm (PCon "ESummary" PWild PWild PWild) () (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (ETuple (EVar "labels") (EListLit (EVar "cell")))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EListLit (EVar "row"))) (EApp (EApp (EVar "Seen") (EVar "Map.empty")) (EVar "Map.empty"))) (EListLit)) (EListLit)))))
(DTypeSig false "flatOfPure" (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "flatOfPure" () (ETuple (EListLit) (EListLit)))
(DTypeSig true "rowFlatMembers" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "rowFlatMembers" ((PVar "labels") (PVar "members")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EBinOp "::" (EApp (EApp (EVar "EffRow") (EVar "labels")) (EVar "None")) (EApp (EApp (EVar "pushMembers") (EVar "members")) (EListLit)))) (EApp (EApp (EVar "Seen") (EVar "Map.empty")) (EVar "Map.empty"))) (EListLit)) (EListLit)))
(DData Private "Seen" () ((variant "Seen" (ConPos (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) ())
(DTypeSig false "seenUnbound" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Bool"))))
(DFunDef false "seenUnbound" ((PVar "id") (PCon "Seen" (PVar "unbounds") PWild)) (EApp (EApp (EVar "has") (EVar "id")) (EVar "unbounds")))
(DTypeSig false "seenJoin" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Bool"))))
(DFunDef false "seenJoin" ((PVar "id") (PCon "Seen" PWild (PVar "joins"))) (EApp (EApp (EVar "has") (EVar "id")) (EVar "joins")))
(DTypeSig false "markUnbound" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Seen"))))
(DFunDef false "markUnbound" ((PVar "id") (PCon "Seen" (PVar "unbounds") (PVar "joins"))) (EApp (EApp (EVar "Seen") (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "unbounds"))) (EVar "joins")))
(DTypeSig false "markJoin" (TyFun (TyCon "Int") (TyFun (TyCon "Seen") (TyCon "Seen"))))
(DFunDef false "markJoin" ((PVar "id") (PCon "Seen" (PVar "unbounds") (PVar "joins"))) (EApp (EApp (EVar "Seen") (EVar "unbounds")) (EApp (EApp (EApp (EVar "insert") (EVar "id")) (ELit LUnit)) (EVar "joins"))))
(DTypeSig false "pushMembers" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "pushMembers" ((PVar "members") (PVar "pending")) (EApp (EApp (EVar "pushMembersRev") (EApp (EVar "reverseL") (EVar "members"))) (EVar "pending")))
(DTypeSig false "pushMembersRev" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "pushMembersRev" ((PVar "members") (PVar "pending")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "member")) (EBinOp "::" (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "member"))) (EVar "acc")))) (EVar "pending")) (EVar "members")))
(DTypeSig false "addLabels" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "addLabels" ((PList) (PVar "chunks")) (EVar "chunks"))
(DFunDef false "addLabels" ((PVar "labels") (PVar "chunks")) (EBinOp "::" (EVar "labels") (EVar "chunks")))
(DTypeSig false "flattenChunks" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "flattenChunks" ((PVar "chunks") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "rest") (PVar "chunk")) (EApp (EApp (EVar "prependChunk") (EVar "chunk")) (EVar "rest")))) (EVar "acc")) (EVar "chunks")))
(DTypeSig false "prependChunk" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "prependChunk" ((PVar "chunk") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "rest") (PVar "atom")) (EBinOp "::" (EVar "atom") (EVar "rest")))) (EVar "acc")) (EApp (EVar "reverseL") (EVar "chunk"))))
(DTypeSig false "rowFlatGo" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyCon "Seen") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))))
(DFunDef false "rowFlatGo" ((PList) PWild (PVar "chunks") (PVar "cells")) (ETuple (EApp (EVar "finishChunks") (EVar "chunks")) (EApp (EVar "reverseL") (EVar "cells"))))
(DFunDef false "rowFlatGo" ((PCons (PCon "EffRow" (PVar "labels") (PVar "tail")) (PVar "pending")) (PVar "seen") (PVar "chunks") (PVar "cells")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoLet false false (PVar "chunks2") (EApp (EApp (EVar "addLabels") (EVar "labels")) (EVar "chunks"))) (DoExpr (EMatch (EVar "tail") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells"))) (arm (PCon "Some" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "seenUnbound") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EApp (EApp (EVar "markUnbound") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EBinOp "::" (EVar "cell") (EVar "cells"))))) (arm (PCon "ESummary" (PVar "id") PWild PWild) () (EIf (EApp (EApp (EVar "seenUnbound") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EApp (EApp (EVar "markUnbound") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EBinOp "::" (EVar "cell") (EVar "cells"))))) (arm (PCon "ELink" (PVar "id") (PVar "row")) () (EIf (EApp (EApp (EVar "seenJoin") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EBinOp "::" (EApp (EApp (EVar "compressLink") (EVar "cell")) (EVar "row")) (EVar "pending"))) (EApp (EApp (EVar "markJoin") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EVar "cells")))) (arm (PCon "EJoin" (PVar "id") PWild (PVar "members")) () (EIf (EApp (EApp (EVar "seenJoin") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EVar "pending")) (EVar "seen")) (EVar "chunks2")) (EVar "cells")) (EApp (EApp (EApp (EApp (EVar "rowFlatGo") (EApp (EApp (EVar "pushMembers") (EVar "members")) (EVar "pending"))) (EApp (EApp (EVar "markJoin") (EVar "id")) (EVar "seen"))) (EVar "chunks2")) (EVar "cells"))))))))))
(DTypeSig false "finishChunks" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "finishChunks" ((PList)) (EListLit))
(DFunDef false "finishChunks" ((PList (PVar "labels"))) (EVar "labels"))
(DFunDef false "finishChunks" ((PVar "chunks")) (EApp (EApp (EVar "atomsUnion") (EListLit)) (EApp (EApp (EVar "flattenChunks") (EVar "chunks")) (EListLit))))
