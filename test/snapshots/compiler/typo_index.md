# META
source_lines=220
stages=DESUGAR,MARK
# SOURCE
-- The names a misspelled name may have meant, as a tree by their letters.  A search
-- for the nearest walks the letters many names share once, and leaves a branch when
-- no name under it can be near enough, so a program with many unbound names does not
-- read every name in scope for each.

import list.{lookup, partition, span}
import support.opcount.{opBump}
import support.ordmap.{omEmpty, omFromNames, omKeys}
import support.util.{minI, startsWith}

-- The names that do not start with a capital, then the ones that do.  The leading
-- case tells a constructor from a value, so a name is never answered for one of the
-- other case.
export data TypoIndex = TypoIndex Branch Branch

-- `Fork ends branches`: the name that ends here, if one does, and the names that go
-- on, by their next letter.
data Branch =
  | Lone (Array Char) String
  | Fork (Option String) (List (Char, Branch))

-- [names] in any order.  A `$`-led name is one the compiler made up: no source can
-- write it, so it is never an answer.
export
typoIndexOf : List String -> TypoIndex
typoIndexOf names =
  let written =
    filter
      (n => n /= "" && not (startsWith "$" n))
      (omKeys (omFromNames names omEmpty))
  let (capital, small) = partition (n => leadsCapital (stringToChars n)) written
  let branchOf ns = branchAt 0 (map (n => (stringToChars n, n)) ns)
  TypoIndex (branchOf small) (branchOf capital)

leadsCapital : Array Char -> Bool
leadsCapital letters =
  arrayLength letters > 0
    && arrayGetUnsafe 0 letters >= 'A'
    && arrayGetUnsafe 0 letters <= 'Z'

-- The branch of [names], in ascending order, which share their first [depth] letters.
branchAt : Int -> List (Array Char, String) -> Branch
branchAt _ [(letters, name)] = Lone letters name
branchAt depth ((letters, name) :: rest)
  | arrayLength letters == depth = Fork (Some name) (branchesAt depth rest)
branchAt depth names = Fork None (branchesAt depth names)

-- PERF: names in ascending order that share a next letter stand together, so the
-- branches are the runs of it.
branchesAt : Int -> List (Array Char, String) -> List (Char, Branch)
branchesAt _ [] = []
branchesAt depth (first :: rest) =
  let letter = arrayGetUnsafe depth (fst first)
  let (run, others) = span (n => arrayGetUnsafe depth (fst n) == letter) rest
  (letter, branchAt (depth + 1) (first :: run)) :: branchesAt depth others

-- The name nearest to [name] within [limit] slips, at most two, as `typoWithin`
-- (`support/util.mdk`) counts them, the first in order where several are as near.
-- [name] itself is no answer.
-- > nearestName 2 "lenght" (typoIndexOf ["height", "length", "lengths"])
-- Some "length"
-- > nearestName 1 "lengt" (typoIndexOf ["Length", "$lengt", "lengt"])
-- None
export
nearestName : Int -> String -> TypoIndex -> Option String
nearestName limit name (TypoIndex small capital) =
  let wanted = stringToChars name
  let names = if leadsCapital wanted then capital else small
  let near = walk wanted names 0 (firstBand wanted) (Nearest (limit + 1) None)
  let (Nearest slips found) = near
  match (swappedName wanted names, found)
    (Some swapped, Some other) if slips == 1 && other < swapped => Some other
    (Some swapped, _) => Some swapped
    (None, _) => found

-- The nearest name met, and its slips; only a nearer one takes its place.  With none
-- met, the slips are one more than the limit.
data Nearest = Nearest Int (Option String)

-- [band] is the `Band` at the [depth] letters that lead to [branch].  The names are met in ascending order, so of several as near the first
-- stays.
walk : Array Char -> Branch -> Int -> Band -> Nearest -> Nearest
walk wanted (Lone letters name) depth0 band0 (best@(Nearest slips _)) = go depth0 band0
  where
    go depth band
      | not (anyBelow slips band) = best
      | depth == arrayLength letters =
        closer name (slipsAtEnd wanted depth band) best
      | otherwise =
        go
          (depth + 1)
          (nextBand wanted (arrayGetUnsafe depth letters) depth band)
walk wanted (Fork ends branches) depth band best =
  let here = match ends
    Some name => closer name (slipsAtEnd wanted depth band) best
    None => best
  walkAll branches here
  where
    walkAll [] met = met
    walkAll ((letter, under) :: rest) (met@(Nearest slips _))
      | isNext wanted letter depth band slips =
        let next = nextBand wanted letter depth band
        walkAll rest (walk wanted under (depth + 1) next met)
      | least + 1 < slips =
        walkAll rest (walk wanted under (depth + 1) elsewhere met)
      | otherwise = walkAll rest met
    least = leastOf band
    -- PERF: a letter that no prefix goes on with leads to one band, whichever it is; no
    -- name has a space.
    elsewhere = if least < 2 then nextBand wanted ' ' depth band else band

-- [best], or [name] when it is [here] slips away and that is nearer.  No slip is [name]
-- itself.
closer : String -> Int -> Nearest -> Nearest
closer name here (best@(Nearest slips _)) =
  if here > 0 && here < slips then Nearest here (Some name) else best

-- At [depth] letters of a name, the slips from them to each prefix of the wanted name
-- from two letters shorter to two longer: any other prefix is more than two slips away.
-- Each takes two bits, the shortest prefix lowest; three stands for three or more, and
-- for a prefix that is not there.
type Band = Int

slot : Int -> Band -> Int
slot k band = if k > 4 then 3 else bitAnd (shiftRight band (2 * k)) 3

bandOf : (Int -> Int) -> Band
bandOf slipsAt =
  fold (band k => bitOr (shiftLeft band 2) (slipsAt k)) 0 [4, 3, 2, 1, 0]

firstBand : Array Char -> Band
firstBand wanted =
  bandOf (k => if k < 2 || k - 2 > arrayLength wanted then 3 else k - 2)

-- The slips of the whole wanted name to the [depth] letters.
slipsAtEnd : Array Char -> Int -> Band -> Int
slipsAtEnd wanted depth band =
  let k = arrayLength wanted - depth + 2
  if k < 0 then 3 else slot k band

leastOf : Band -> Int
leastOf band = go 0 3
  where
    go k least = if k > 4 then least else go (k + 1) (minI least (slot k band))

-- Whether some prefix under [slips] slips goes on with [letter].  Where every slip that
-- is allowed has been made, only such a letter leads to a name near enough.
isNext : Array Char -> Char -> Int -> Band -> Int -> Bool
isNext wanted letter depth band slips = go 0
  where
    go k = k <= 4 && (follows k (depth + k - 2) || go (k + 1))
    follows k at =
      at >= 0
        && at < arrayLength wanted
        && arrayGetUnsafe at wanted == letter
        && slot k band < slips

anyBelow : Int -> Band -> Bool
anyBelow bound band = go 0
  where
    go k = k <= 4 && (slot k band < bound || go (k + 1))

-- The band one [letter] further than [depth]: a letter left out, put in, or replaced is
-- one slip.
nextBand : Array Char -> Char -> Int -> Band -> Band
nextBand wanted letter depth band =
  opBump ()
  go 0 3 0
  where
    go k left next
      | k > 4 = next
      | otherwise =
        let size = depth + k - 1
        let here =
          if size < 0 || size > arrayLength wanted then
            3
          else
            let moved = minI 3 (minI (slot (k + 1) band) left + 1)
            if size == 0 then
              moved
            else if arrayGetUnsafe (size - 1) wanted == letter then
              minI moved (slot k band)
            else
              minI moved (slot k band + 1)
        go (k + 1) here (bitOr next (shiftLeft here (2 * k)))

-- The first name in order that is [wanted] with two neighbouring letters exchanged,
-- which is one slip.
swappedName : Array Char -> Branch -> Option String
swappedName wanted names = go 0 None
  where
    go i best
      | i + 1 >= arrayLength wanted = best
      | arrayGetUnsafe i wanted == arrayGetUnsafe (i + 1) wanted =
        go (i + 1) best
      | otherwise = go (i + 1) (firstOf best (held (swappedAt i) 0 names))
    swappedAt i k
      | k == i = arrayGetUnsafe (i + 1) wanted
      | k == i + 1 = arrayGetUnsafe i wanted
      | otherwise = arrayGetUnsafe k wanted
    size = arrayLength wanted
    held letterAt k (Lone letters name) =
      if arrayLength letters == size && agrees letterAt letters k then
        Some name
      else
        None
    held letterAt k (Fork ends branches)
      | k == size = ends
      | otherwise = match lookup (letterAt k) branches
        Some branch => held letterAt (k + 1) branch
        None => None
    agrees letterAt letters k =
      k == size
        || arrayGetUnsafe k letters == letterAt k
          && agrees letterAt letters (k + 1)

firstOf : Option String -> Option String -> Option String
firstOf (Some a) (Some b) = Some (min a b)
firstOf None b = b
firstOf a None = a
# DESUGAR
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "partition" false) (mem "span" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "minI" false) (mem "startsWith" false))))
(DData Abstract "TypoIndex" () ((variant "TypoIndex" (ConPos (TyCon "Branch") (TyCon "Branch")))) ())
(DData Private "Branch" () ((variant "Lone" (ConPos (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))) (variant "Fork" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Branch")))))) ())
(DTypeSig true "typoIndexOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "TypoIndex")))
(DFunDef false "typoIndexOf" ((PVar "names")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "n")))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))))) (DoLet false false (PTuple (PVar "capital") (PVar "small")) (EApp (EApp (EVar "partition") (ELam ((PVar "n")) (EApp (EVar "leadsCapital") (EApp (EVar "stringToChars") (EVar "n"))))) (EVar "written"))) (DoLet false true (PVar "branchOf") (ELam ((PVar "ns")) (EApp (EApp (EVar "branchAt") (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "stringToChars") (EVar "n")) (EVar "n")))) (EVar "ns"))))) (DoExpr (EApp (EApp (EVar "TypoIndex") (EApp (EVar "branchOf") (EVar "small"))) (EApp (EVar "branchOf") (EVar "capital"))))))
(DTypeSig false "leadsCapital" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "leadsCapital" ((PVar "letters")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "letters")) (ELit (LInt 0))) (EBinOp ">=" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "letters")) (ELit (LChar "A")))) (EBinOp "<=" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "letters")) (ELit (LChar "Z")))))
(DTypeSig false "branchAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))) (TyCon "Branch"))))
(DFunDef false "branchAt" (PWild (PList (PTuple (PVar "letters") (PVar "name")))) (EApp (EApp (EVar "Lone") (EVar "letters")) (EVar "name")))
(DFunDef false "branchAt" ((PVar "depth") (PCons (PTuple (PVar "letters") (PVar "name")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "letters")) (EVar "depth")) (EApp (EApp (EVar "Fork") (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "branchesAt") (EVar "depth")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "branchAt" ((PVar "depth") (PVar "names")) (EApp (EApp (EVar "Fork") (EVar "None")) (EApp (EApp (EVar "branchesAt") (EVar "depth")) (EVar "names"))))
(DTypeSig false "branchesAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Branch"))))))
(DFunDef false "branchesAt" (PWild (PList)) (EListLit))
(DFunDef false "branchesAt" ((PVar "depth") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PVar "letter") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "depth")) (EApp (EVar "fst") (EVar "first")))) (DoLet false false (PTuple (PVar "run") (PVar "others")) (EApp (EApp (EVar "span") (ELam ((PVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "depth")) (EApp (EVar "fst") (EVar "n"))) (EVar "letter")))) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "letter") (EApp (EApp (EVar "branchAt") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EBinOp "::" (EVar "first") (EVar "run")))) (EApp (EApp (EVar "branchesAt") (EVar "depth")) (EVar "others"))))))
(DTypeSig true "nearestName" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TypoIndex") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nearestName" ((PVar "limit") (PVar "name") (PCon "TypoIndex" (PVar "small") (PVar "capital"))) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "stringToChars") (EVar "name"))) (DoLet false false (PVar "names") (EIf (EApp (EVar "leadsCapital") (EVar "wanted")) (EVar "capital") (EVar "small"))) (DoLet false false (PVar "near") (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "wanted")) (EVar "names")) (ELit (LInt 0))) (EApp (EVar "firstBand") (EVar "wanted"))) (EApp (EApp (EVar "Nearest") (EBinOp "+" (EVar "limit") (ELit (LInt 1)))) (EVar "None")))) (DoLet false false (PCon "Nearest" (PVar "slips") (PVar "found")) (EVar "near")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "swappedName") (EVar "wanted")) (EVar "names")) (EVar "found")) (arm (PTuple (PCon "Some" (PVar "swapped")) (PCon "Some" (PVar "other"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "slips") (ELit (LInt 1))) (EBinOp "<" (EVar "other") (EVar "swapped"))))) (EApp (EVar "Some") (EVar "other"))) (arm (PTuple (PCon "Some" (PVar "swapped")) PWild) () (EApp (EVar "Some") (EVar "swapped"))) (arm (PTuple (PCon "None") PWild) () (EVar "found"))))))
(DData Private "Nearest" () ((variant "Nearest" (ConPos (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "walk" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Branch") (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyFun (TyCon "Nearest") (TyCon "Nearest")))))))
(DFunDef false "walk" ((PVar "wanted") (PCon "Lone" (PVar "letters") (PVar "name")) (PVar "depth0") (PVar "band0") (PAs "best" (PCon "Nearest" (PVar "slips") PWild))) (ELetGroup ((lgb "go" (clause ((PVar "depth") (PVar "band")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyBelow") (EVar "slips")) (EVar "band"))) (EVar "best") (EIf (EBinOp "==" (EVar "depth") (EApp (EVar "arrayLength") (EVar "letters"))) (EApp (EApp (EApp (EVar "closer") (EVar "name")) (EApp (EApp (EApp (EVar "slipsAtEnd") (EVar "wanted")) (EVar "depth")) (EVar "band"))) (EVar "best")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "nextBand") (EVar "wanted")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "depth")) (EVar "letters"))) (EVar "depth")) (EVar "band"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "depth0")) (EVar "band0"))))
(DFunDef false "walk" ((PVar "wanted") (PCon "Fork" (PVar "ends") (PVar "branches")) (PVar "depth") (PVar "band") (PVar "best")) (ELetGroup ((lgb "walkAll" (clause ((PList) (PVar "met")) (EVar "met")) (clause ((PCons (PTuple (PVar "letter") (PVar "under")) (PVar "rest")) (PAs "met" (PCon "Nearest" (PVar "slips") PWild))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isNext") (EVar "wanted")) (EVar "letter")) (EVar "depth")) (EVar "band")) (EVar "slips")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "nextBand") (EVar "wanted")) (EVar "letter")) (EVar "depth")) (EVar "band"))) (DoExpr (EApp (EApp (EVar "walkAll") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "wanted")) (EVar "under")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "next")) (EVar "met"))))) (EIf (EBinOp "<" (EBinOp "+" (EVar "least") (ELit (LInt 1))) (EVar "slips")) (EApp (EApp (EVar "walkAll") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "wanted")) (EVar "under")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "elsewhere")) (EVar "met"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "walkAll") (EVar "rest")) (EVar "met")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "least" (clause () (EApp (EVar "leastOf") (EVar "band")))) (lgb "elsewhere" (clause () (EIf (EBinOp "<" (EVar "least") (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "nextBand") (EVar "wanted")) (ELit (LChar " "))) (EVar "depth")) (EVar "band")) (EVar "band"))))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "ends") (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "closer") (EVar "name")) (EApp (EApp (EApp (EVar "slipsAtEnd") (EVar "wanted")) (EVar "depth")) (EVar "band"))) (EVar "best"))) (arm (PCon "None") () (EVar "best")))) (DoExpr (EApp (EApp (EVar "walkAll") (EVar "branches")) (EVar "here"))))))
(DTypeSig false "closer" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Nearest") (TyCon "Nearest")))))
(DFunDef false "closer" ((PVar "name") (PVar "here") (PAs "best" (PCon "Nearest" (PVar "slips") PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "here") (ELit (LInt 0))) (EBinOp "<" (EVar "here") (EVar "slips"))) (EApp (EApp (EVar "Nearest") (EVar "here")) (EApp (EVar "Some") (EVar "name"))) (EVar "best")))
(DTypeAlias false "Band" () (TyCon "Int"))
(DTypeSig false "slot" (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Int"))))
(DFunDef false "slot" ((PVar "k") (PVar "band")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 4))) (ELit (LInt 3)) (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "band")) (EBinOp "*" (ELit (LInt 2)) (EVar "k")))) (ELit (LInt 3)))))
(DTypeSig false "bandOf" (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyCon "Band")))
(DFunDef false "bandOf" ((PVar "slipsAt")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "band") (PVar "k")) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "band")) (ELit (LInt 2)))) (EApp (EVar "slipsAt") (EVar "k"))))) (ELit (LInt 0))) (EListLit (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))))
(DTypeSig false "firstBand" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Band")))
(DFunDef false "firstBand" ((PVar "wanted")) (EApp (EVar "bandOf") (ELam ((PVar "k")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 2))) (EBinOp ">" (EBinOp "-" (EVar "k") (ELit (LInt 2))) (EApp (EVar "arrayLength") (EVar "wanted")))) (ELit (LInt 3)) (EBinOp "-" (EVar "k") (ELit (LInt 2)))))))
(DTypeSig false "slipsAtEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Int")))))
(DFunDef false "slipsAtEnd" ((PVar "wanted") (PVar "depth") (PVar "band")) (EBlock (DoLet false false (PVar "k") (EBinOp "+" (EBinOp "-" (EApp (EVar "arrayLength") (EVar "wanted")) (EVar "depth")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "<" (EVar "k") (ELit (LInt 0))) (ELit (LInt 3)) (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band"))))))
(DTypeSig false "leastOf" (TyFun (TyCon "Band") (TyCon "Int")))
(DFunDef false "leastOf" ((PVar "band")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "least")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 4))) (EVar "least") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "minI") (EVar "least")) (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 3)))))
(DTypeSig false "isNext" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "isNext" ((PVar "wanted") (PVar "letter") (PVar "depth") (PVar "band") (PVar "slips")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EBinOp "&&" (EBinOp "<=" (EVar "k") (ELit (LInt 4))) (EBinOp "||" (EApp (EApp (EVar "follows") (EVar "k")) (EBinOp "-" (EBinOp "+" (EVar "depth") (EVar "k")) (ELit (LInt 2)))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))) (lgb "follows" (clause ((PVar "k") (PVar "at")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "at") (ELit (LInt 0))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "wanted")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "wanted")) (EVar "letter"))) (EBinOp "<" (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")) (EVar "slips")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "anyBelow" (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Bool"))))
(DFunDef false "anyBelow" ((PVar "bound") (PVar "band")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EBinOp "&&" (EBinOp "<=" (EVar "k") (ELit (LInt 4))) (EBinOp "||" (EBinOp "<" (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")) (EVar "bound")) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "nextBand" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Band"))))))
(DFunDef false "nextBand" ((PVar "wanted") (PVar "letter") (PVar "depth") (PVar "band")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "left") (PVar "next")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 4))) (EVar "next") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "size") (EBinOp "-" (EBinOp "+" (EVar "depth") (EVar "k")) (ELit (LInt 1)))) (DoLet false false (PVar "here") (EIf (EBinOp "||" (EBinOp "<" (EVar "size") (ELit (LInt 0))) (EBinOp ">" (EVar "size") (EApp (EVar "arrayLength") (EVar "wanted")))) (ELit (LInt 3)) (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "minI") (ELit (LInt 3))) (EBinOp "+" (EApp (EApp (EVar "minI") (EApp (EApp (EVar "slot") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "band"))) (EVar "left")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "moved") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "size") (ELit (LInt 1)))) (EVar "wanted")) (EVar "letter")) (EApp (EApp (EVar "minI") (EVar "moved")) (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band"))) (EApp (EApp (EVar "minI") (EVar "moved")) (EBinOp "+" (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")) (ELit (LInt 1)))))))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "here")) (EApp (EApp (EVar "bitOr") (EVar "next")) (EApp (EApp (EVar "shiftLeft") (EVar "here")) (EBinOp "*" (ELit (LInt 2)) (EVar "k"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 0)))))))
(DTypeSig false "swappedName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Branch") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "swappedName" ((PVar "wanted") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "best")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "wanted"))) (EVar "best") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "wanted")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "wanted"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "best")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "firstOf") (EVar "best")) (EApp (EApp (EApp (EVar "held") (EApp (EVar "swappedAt") (EVar "i"))) (ELit (LInt 0))) (EVar "names")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "swappedAt" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "wanted")) (EIf (EBinOp "==" (EVar "k") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "wanted")) (EIf (EVar "otherwise") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "wanted")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "size" (clause () (EApp (EVar "arrayLength") (EVar "wanted")))) (lgb "held" (clause ((PVar "letterAt") (PVar "k") (PCon "Lone" (PVar "letters") (PVar "name"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "letters")) (EVar "size")) (EApp (EApp (EApp (EVar "agrees") (EVar "letterAt")) (EVar "letters")) (EVar "k"))) (EApp (EVar "Some") (EVar "name")) (EVar "None"))) (clause ((PVar "letterAt") (PVar "k") (PCon "Fork" (PVar "ends") (PVar "branches"))) (EIf (EBinOp "==" (EVar "k") (EVar "size")) (EVar "ends") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookup") (EApp (EVar "letterAt") (EVar "k"))) (EVar "branches")) (arm (PCon "Some" (PVar "branch")) () (EApp (EApp (EApp (EVar "held") (EVar "letterAt")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "branch"))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "agrees" (clause ((PVar "letterAt") (PVar "letters") (PVar "k")) (EBinOp "||" (EBinOp "==" (EVar "k") (EVar "size")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "letters")) (EApp (EVar "letterAt") (EVar "k"))) (EApp (EApp (EApp (EVar "agrees") (EVar "letterAt")) (EVar "letters")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "None"))))
(DTypeSig false "firstOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstOf" ((PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) (EApp (EVar "Some") (EApp (EApp (EVar "min") (EVar "a")) (EVar "b"))))
(DFunDef false "firstOf" ((PCon "None") (PVar "b")) (EVar "b"))
(DFunDef false "firstOf" ((PVar "a") (PCon "None")) (EVar "a"))
# MARK
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "partition" false) (mem "span" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "minI" false) (mem "startsWith" false))))
(DData Abstract "TypoIndex" () ((variant "TypoIndex" (ConPos (TyCon "Branch") (TyCon "Branch")))) ())
(DData Private "Branch" () ((variant "Lone" (ConPos (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))) (variant "Fork" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Branch")))))) ())
(DTypeSig true "typoIndexOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "TypoIndex")))
(DFunDef false "typoIndexOf" ((PVar "names")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "&&" (EBinOp "/=" (EVar "n") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "n")))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))))) (DoLet false false (PTuple (PVar "capital") (PVar "small")) (EApp (EApp (EVar "partition") (ELam ((PVar "n")) (EApp (EVar "leadsCapital") (EApp (EVar "stringToChars") (EVar "n"))))) (EVar "written"))) (DoLet false true (PVar "branchOf") (ELam ((PVar "ns")) (EApp (EApp (EVar "branchAt") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "stringToChars") (EVar "n")) (EVar "n")))) (EVar "ns"))))) (DoExpr (EApp (EApp (EVar "TypoIndex") (EApp (EVar "branchOf") (EVar "small"))) (EApp (EVar "branchOf") (EVar "capital"))))))
(DTypeSig false "leadsCapital" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "leadsCapital" ((PVar "letters")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "letters")) (ELit (LInt 0))) (EBinOp ">=" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "letters")) (ELit (LChar "A")))) (EBinOp "<=" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "letters")) (ELit (LChar "Z")))))
(DTypeSig false "branchAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))) (TyCon "Branch"))))
(DFunDef false "branchAt" (PWild (PList (PTuple (PVar "letters") (PVar "name")))) (EApp (EApp (EVar "Lone") (EVar "letters")) (EVar "name")))
(DFunDef false "branchAt" ((PVar "depth") (PCons (PTuple (PVar "letters") (PVar "name")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "letters")) (EVar "depth")) (EApp (EApp (EVar "Fork") (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "branchesAt") (EVar "depth")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "branchAt" ((PVar "depth") (PVar "names")) (EApp (EApp (EVar "Fork") (EVar "None")) (EApp (EApp (EVar "branchesAt") (EVar "depth")) (EVar "names"))))
(DTypeSig false "branchesAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "Char") (TyCon "Branch"))))))
(DFunDef false "branchesAt" (PWild (PList)) (EListLit))
(DFunDef false "branchesAt" ((PVar "depth") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PVar "letter") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "depth")) (EApp (EVar "fst") (EVar "first")))) (DoLet false false (PTuple (PVar "run") (PVar "others")) (EApp (EApp (EVar "span") (ELam ((PVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "depth")) (EApp (EVar "fst") (EVar "n"))) (EVar "letter")))) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "letter") (EApp (EApp (EVar "branchAt") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EBinOp "::" (EVar "first") (EVar "run")))) (EApp (EApp (EVar "branchesAt") (EVar "depth")) (EVar "others"))))))
(DTypeSig true "nearestName" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TypoIndex") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nearestName" ((PVar "limit") (PVar "name") (PCon "TypoIndex" (PVar "small") (PVar "capital"))) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "stringToChars") (EVar "name"))) (DoLet false false (PVar "names") (EIf (EApp (EVar "leadsCapital") (EVar "wanted")) (EVar "capital") (EVar "small"))) (DoLet false false (PVar "near") (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "wanted")) (EVar "names")) (ELit (LInt 0))) (EApp (EVar "firstBand") (EVar "wanted"))) (EApp (EApp (EVar "Nearest") (EBinOp "+" (EVar "limit") (ELit (LInt 1)))) (EVar "None")))) (DoLet false false (PCon "Nearest" (PVar "slips") (PVar "found")) (EVar "near")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "swappedName") (EVar "wanted")) (EVar "names")) (EVar "found")) (arm (PTuple (PCon "Some" (PVar "swapped")) (PCon "Some" (PVar "other"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "slips") (ELit (LInt 1))) (EBinOp "<" (EVar "other") (EVar "swapped"))))) (EApp (EVar "Some") (EVar "other"))) (arm (PTuple (PCon "Some" (PVar "swapped")) PWild) () (EApp (EVar "Some") (EVar "swapped"))) (arm (PTuple (PCon "None") PWild) () (EVar "found"))))))
(DData Private "Nearest" () ((variant "Nearest" (ConPos (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "walk" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Branch") (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyFun (TyCon "Nearest") (TyCon "Nearest")))))))
(DFunDef false "walk" ((PVar "wanted") (PCon "Lone" (PVar "letters") (PVar "name")) (PVar "depth0") (PVar "band0") (PAs "best" (PCon "Nearest" (PVar "slips") PWild))) (ELetGroup ((lgb "go" (clause ((PVar "depth") (PVar "band")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyBelow") (EVar "slips")) (EVar "band"))) (EVar "best") (EIf (EBinOp "==" (EVar "depth") (EApp (EVar "arrayLength") (EVar "letters"))) (EApp (EApp (EApp (EVar "closer") (EVar "name")) (EApp (EApp (EApp (EVar "slipsAtEnd") (EVar "wanted")) (EVar "depth")) (EVar "band"))) (EVar "best")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "nextBand") (EVar "wanted")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "depth")) (EVar "letters"))) (EVar "depth")) (EVar "band"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "depth0")) (EVar "band0"))))
(DFunDef false "walk" ((PVar "wanted") (PCon "Fork" (PVar "ends") (PVar "branches")) (PVar "depth") (PVar "band") (PVar "best")) (ELetGroup ((lgb "walkAll" (clause ((PList) (PVar "met")) (EVar "met")) (clause ((PCons (PTuple (PVar "letter") (PVar "under")) (PVar "rest")) (PAs "met" (PCon "Nearest" (PVar "slips") PWild))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isNext") (EVar "wanted")) (EVar "letter")) (EVar "depth")) (EVar "band")) (EVar "slips")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "nextBand") (EVar "wanted")) (EVar "letter")) (EVar "depth")) (EVar "band"))) (DoExpr (EApp (EApp (EVar "walkAll") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "wanted")) (EVar "under")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "next")) (EVar "met"))))) (EIf (EBinOp "<" (EBinOp "+" (EVar "least") (ELit (LInt 1))) (EVar "slips")) (EApp (EApp (EVar "walkAll") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "walk") (EVar "wanted")) (EVar "under")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "elsewhere")) (EVar "met"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "walkAll") (EVar "rest")) (EVar "met")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "least" (clause () (EApp (EVar "leastOf") (EVar "band")))) (lgb "elsewhere" (clause () (EIf (EBinOp "<" (EVar "least") (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "nextBand") (EVar "wanted")) (ELit (LChar " "))) (EVar "depth")) (EVar "band")) (EVar "band"))))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "ends") (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "closer") (EVar "name")) (EApp (EApp (EApp (EVar "slipsAtEnd") (EVar "wanted")) (EVar "depth")) (EVar "band"))) (EVar "best"))) (arm (PCon "None") () (EVar "best")))) (DoExpr (EApp (EApp (EVar "walkAll") (EVar "branches")) (EVar "here"))))))
(DTypeSig false "closer" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Nearest") (TyCon "Nearest")))))
(DFunDef false "closer" ((PVar "name") (PVar "here") (PAs "best" (PCon "Nearest" (PVar "slips") PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "here") (ELit (LInt 0))) (EBinOp "<" (EVar "here") (EVar "slips"))) (EApp (EApp (EVar "Nearest") (EVar "here")) (EApp (EVar "Some") (EVar "name"))) (EVar "best")))
(DTypeAlias false "Band" () (TyCon "Int"))
(DTypeSig false "slot" (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Int"))))
(DFunDef false "slot" ((PVar "k") (PVar "band")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 4))) (ELit (LInt 3)) (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "band")) (EBinOp "*" (ELit (LInt 2)) (EVar "k")))) (ELit (LInt 3)))))
(DTypeSig false "bandOf" (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyCon "Band")))
(DFunDef false "bandOf" ((PVar "slipsAt")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "band") (PVar "k")) (EApp (EApp (EVar "bitOr") (EApp (EApp (EVar "shiftLeft") (EVar "band")) (ELit (LInt 2)))) (EApp (EVar "slipsAt") (EVar "k"))))) (ELit (LInt 0))) (EListLit (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))))
(DTypeSig false "firstBand" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Band")))
(DFunDef false "firstBand" ((PVar "wanted")) (EApp (EVar "bandOf") (ELam ((PVar "k")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 2))) (EBinOp ">" (EBinOp "-" (EVar "k") (ELit (LInt 2))) (EApp (EVar "arrayLength") (EVar "wanted")))) (ELit (LInt 3)) (EBinOp "-" (EVar "k") (ELit (LInt 2)))))))
(DTypeSig false "slipsAtEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Int")))))
(DFunDef false "slipsAtEnd" ((PVar "wanted") (PVar "depth") (PVar "band")) (EBlock (DoLet false false (PVar "k") (EBinOp "+" (EBinOp "-" (EApp (EVar "arrayLength") (EVar "wanted")) (EVar "depth")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "<" (EVar "k") (ELit (LInt 0))) (ELit (LInt 3)) (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band"))))))
(DTypeSig false "leastOf" (TyFun (TyCon "Band") (TyCon "Int")))
(DFunDef false "leastOf" ((PVar "band")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "least")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 4))) (EVar "least") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "minI") (EVar "least")) (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 3)))))
(DTypeSig false "isNext" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "isNext" ((PVar "wanted") (PVar "letter") (PVar "depth") (PVar "band") (PVar "slips")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EBinOp "&&" (EBinOp "<=" (EVar "k") (ELit (LInt 4))) (EBinOp "||" (EApp (EApp (EVar "follows") (EVar "k")) (EBinOp "-" (EBinOp "+" (EVar "depth") (EVar "k")) (ELit (LInt 2)))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))) (lgb "follows" (clause ((PVar "k") (PVar "at")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "at") (ELit (LInt 0))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "wanted")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "wanted")) (EVar "letter"))) (EBinOp "<" (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")) (EVar "slips")))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "anyBelow" (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Bool"))))
(DFunDef false "anyBelow" ((PVar "bound") (PVar "band")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EBinOp "&&" (EBinOp "<=" (EVar "k") (ELit (LInt 4))) (EBinOp "||" (EBinOp "<" (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")) (EVar "bound")) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "nextBand" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyFun (TyCon "Band") (TyCon "Band"))))))
(DFunDef false "nextBand" ((PVar "wanted") (PVar "letter") (PVar "depth") (PVar "band")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "left") (PVar "next")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 4))) (EVar "next") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "size") (EBinOp "-" (EBinOp "+" (EVar "depth") (EVar "k")) (ELit (LInt 1)))) (DoLet false false (PVar "here") (EIf (EBinOp "||" (EBinOp "<" (EVar "size") (ELit (LInt 0))) (EBinOp ">" (EVar "size") (EApp (EVar "arrayLength") (EVar "wanted")))) (ELit (LInt 3)) (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "minI") (ELit (LInt 3))) (EBinOp "+" (EApp (EApp (EVar "minI") (EApp (EApp (EVar "slot") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "band"))) (EVar "left")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EVar "size") (ELit (LInt 0))) (EVar "moved") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "size") (ELit (LInt 1)))) (EVar "wanted")) (EVar "letter")) (EApp (EApp (EVar "minI") (EVar "moved")) (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band"))) (EApp (EApp (EVar "minI") (EVar "moved")) (EBinOp "+" (EApp (EApp (EVar "slot") (EVar "k")) (EVar "band")) (ELit (LInt 1)))))))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "here")) (EApp (EApp (EVar "bitOr") (EVar "next")) (EApp (EApp (EVar "shiftLeft") (EVar "here")) (EBinOp "*" (ELit (LInt 2)) (EVar "k"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 0)))))))
(DTypeSig false "swappedName" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Branch") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "swappedName" ((PVar "wanted") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "best")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "wanted"))) (EVar "best") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "wanted")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "wanted"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "best")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "firstOf") (EVar "best")) (EApp (EApp (EApp (EVar "held") (EApp (EVar "swappedAt") (EVar "i"))) (ELit (LInt 0))) (EVar "names")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "swappedAt" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "wanted")) (EIf (EBinOp "==" (EVar "k") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "wanted")) (EIf (EVar "otherwise") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "wanted")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "size" (clause () (EApp (EVar "arrayLength") (EVar "wanted")))) (lgb "held" (clause ((PVar "letterAt") (PVar "k") (PCon "Lone" (PVar "letters") (PVar "name"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "letters")) (EVar "size")) (EApp (EApp (EApp (EVar "agrees") (EVar "letterAt")) (EVar "letters")) (EVar "k"))) (EApp (EVar "Some") (EVar "name")) (EVar "None"))) (clause ((PVar "letterAt") (PVar "k") (PCon "Fork" (PVar "ends") (PVar "branches"))) (EIf (EBinOp "==" (EVar "k") (EVar "size")) (EVar "ends") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookup") (EApp (EVar "letterAt") (EVar "k"))) (EVar "branches")) (arm (PCon "Some" (PVar "branch")) () (EApp (EApp (EApp (EVar "held") (EVar "letterAt")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "branch"))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "agrees" (clause ((PVar "letterAt") (PVar "letters") (PVar "k")) (EBinOp "||" (EBinOp "==" (EVar "k") (EVar "size")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "letters")) (EApp (EVar "letterAt") (EVar "k"))) (EApp (EApp (EApp (EVar "agrees") (EVar "letterAt")) (EVar "letters")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "None"))))
(DTypeSig false "firstOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstOf" ((PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "min") (EVar "a")) (EVar "b"))))
(DFunDef false "firstOf" ((PCon "None") (PVar "b")) (EVar "b"))
(DFunDef false "firstOf" ((PVar "a") (PCon "None")) (EVar "a"))
