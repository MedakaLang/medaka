# META
source_lines=712
stages=DESUGAR,MARK
# SOURCE
-- Shared internal helpers for the self-hosted compiler stages.  compiler
-- deliberately avoids the standard library (see AGENTS.md for why), so the small
-- list/string/option utilities every stage needs live here once instead of being
-- re-implemented per file.  All stages — typecheck.mdk included — import from here;
-- when you need a generic helper, add it here rather than hand-rolling a local copy.
-- Companion themed modules: support/char.mdk (ASCII char predicates),
-- support/path.mdk (filesystem path string ops), support/ordmap.mdk (OrdMap).

import support.opcount.{opBump}
import support.path.{dirOf}
import list.{reverse, zip}
import hash_map.{HashMap, insertInPlace}
import hash_set as Seen
import string.{join, split, startsWith as stdStartsWith}
import support.char.{isIdentChar}

-- `opBump` counts one scan step for the perf gate's OP-COUNT arm (#884); it is a
-- pure write-only side channel (see support/opcount.mdk) and is a NO-OP unless a
-- profiler driver turned counting on, so it cannot change the emitted IR for any
-- input and does not perturb the `||` short-circuit below.
--
-- DECLINED for delegation to the prelude `Foldable` methods (`elem`/`length`/
-- `any`/`all` in stdlib/core.mdk) per S-util-delegate (#2352/#2278) and the
-- standing AGENTS.md [T-STDLIB-IMPORT] anti-pattern ("Don't delegate hot
-- monomorphic helpers to prelude Foldable methods"): `core.mdk`'s `any`/`all`/
-- `elem` are all built on `fold`, and `fold`'s own doc comment says outright
-- "These do *not* short-circuit because `fold` itself doesn't" — delegating
-- would turn `contains`'s early-exit `||` scan into an unconditional full
-- scan, which is a real behavior/complexity change (not parity), and it would
-- also make `opBump` impossible to fire "once per scan step" (it can only
-- fire once per element visited if the caller controls the recursion, and a
-- `fold`-based body doesn't expose that) — silently blinding the OP-COUNT
-- arm's #986/#990 quadratic regression detectors. Kept hand-rolled, unchanged.
export
contains : String -> List String -> Bool
contains _ [] = False
contains x (y :: ys) =
  opBump ()
  x == y || contains x ys

-- DECLINED (Foldable dispatch, see `contains` above — AGENTS.md names `length`
-- explicitly). Kept hand-rolled, unchanged.
export
listLen : List a -> Int
listLen xs = listLenFrom 0 xs

-- Accumulating half of `listLen`: the count is carried down rather than rebuilt on the
-- way back up, so the walk runs in constant stack for the run-wide channels the
-- typechecker measures.
listLenFrom : Int -> List a -> Int
listLenFrom n [] = n
listLenFrom n (_ :: xs) = listLenFrom (n + 1) xs

export
reverseL : List a -> List a
reverseL xs = reverse xs

-- DECLINED (Foldable dispatch + no short-circuit, see `contains` above).
-- Kept hand-rolled, unchanged.
export
anyList : (a -> Bool) -> List a -> Bool
anyList _ [] = False
anyList p (x :: xs) = p x || anyList p xs

-- DECLINED (Foldable dispatch + no short-circuit, see `contains` above).
-- Kept hand-rolled, unchanged.
export
allList : (a -> Bool) -> List a -> Bool
allList _ [] = True
allList p (x :: xs) = p x && allList p xs

-- first value bound to a String key in an association list.
--
-- DECLINED for delegation to `list.lookup` (stdlib/list.mdk:258) per
-- S-util-delegate (#2352/#2278): `list.lookup` short-circuits and is not
-- Foldable-dispatched (no issue there), but it has no `opBump` call, and
-- `stdlib/list.mdk` is out of scope to edit (packet §5). `test/
-- diff_compiler_perf_scaling.sh`'s wasm-dispatch OP-COUNT row (~line 3636)
-- depends on `lookupAssoc` opBump-ing once per scan step to grade #986's
-- quadratic regression detector ("Only the deterministic OP-COUNT sees it:
-- `lookupAssoc` `opBump`s once per scan step") — a straight delegation would
-- drop that instrumentation and silently blind the gate, contradicting this
-- packet's own §4 fact that opBump "MUST still fire ... or the perf gate's
-- OP-COUNT arm ... goes silently blind." Kept hand-rolled, unchanged.
export
lookupAssoc : String -> List (String, b) -> Option b
lookupAssoc _ [] = None
lookupAssoc k ((k2, v) :: rest)
  | k == k2 = let _ = opBump () in Some v
  | otherwise = let _ = opBump () in lookupAssoc k rest

-- Drop every entry with this key from an assoc list.  The MRU caches
-- (frontend/parse_cache, frontend/desugar_cache, driver/loader, driver/
-- diagnostics) use it to refresh a key's position: drop, then prepend.
export
dropAssoc : String -> List (String, b) -> List (String, b)
dropAssoc _ [] = []
dropAssoc k ((k2, v) :: rest)
  | k == k2 = dropAssoc k rest
  | otherwise = (k2, v) :: dropAssoc k rest

-- Join string pieces with a separator.  Delegates to stdlib `string.join`
-- (`stringConcat (intersperse sep parts)` — one pass, O(total length)).  Kept
-- as a named export so
-- the compiler consumers stay unedited.  Importing `string` is near-free here:
-- String's instances live in `core` (always-present prelude), so the import adds
-- no new instance surface — only `join` itself (2026-06-30 util migration note).
export
joinWith : String -> List String -> String
joinWith sep xs = join sep xs

export
joinNl : List String -> String
joinNl xs = joinWith "\n" xs

-- [a] and [b] on two lines; the other alone when one is empty.
export
joinNonEmpty : String -> String -> String
joinNonEmpty "" b = b
joinNonEmpty a "" = a
joinNonEmpty a b = "\{a}\n\{b}"

-- Split a string on '\n' into its lines.  No newline is retained; a trailing
-- '\n' yields a final empty string, and the empty string yields [""].  Inverse
-- of joinNl on newline-free pieces.  (Centralizes the latent splitNl cluster —
-- see HELPER-CENSUS.md — used by the formatter to interleave inner-block
-- trailing comments into a rendered decl's output lines.)
export
splitNl : String -> List String
splitNl s =
  let chars = stringToChars s
  splitNlGo chars (arrayLength chars) 0 0

splitNlGo : Array Char -> Int -> Int -> Int -> List String
splitNlGo chars n start0 i0 = go start0 i0
  where
    go start i
      | i >= n = [stringFromChars (arraySubChars chars start n)]
      | arrayGetUnsafe i chars == '\n' =
        stringFromChars (arraySubChars chars start i) :: go (i + 1) (i + 1)
      | otherwise = go start (i + 1)

-- Split a string on a given character.  Like splitNl but parameterised on the
-- separator.  An empty string yields [""] (one empty segment); a trailing
-- separator yields a final empty string.  Delegates to stdlib `string.split`
-- (single-character String -> List String), boxing the `Char` as a 1-char
-- `String` via `charToStr` since stdlib has no `Char`-keyed split.
export
splitOnChar : Char -> String -> List String
splitOnChar sep s = split (charToStr sep) s

-- Join dotted path components with "." in O(total length) (see joinWith).
export
joinDot : List String -> String
joinDot xs = joinWith "." xs

-- canonical for #242/#243: order-preserving dedup keeping the FIRST occurrence
-- (NOT sorted), generalized over a String key projection.  Uses the shared
-- support.ordmap weight-balanced tree as a `seen` set for O(log n) membership →
-- O(n·log n) overall, vs the naive O(n²) list-scan copies the stages carry.
-- This is the shared migration target other stages route their dedup/dedupBy
-- clones through.  Keep it monomorphic (no prelude Foldable delegation) — `dedup`
-- runs on HOT paths.
--
-- `check` is the GC-bound stage (compiler/AGENTS.md), so what a call allocates
-- matters more than what it compares.  A list of up to `dedupScanLimit` elements
-- is deduplicated by scanning the keys already kept, which allocates one cons
-- per kept element; a longer one uses a hash set, one bucket entry per kept
-- element.  A key that must be BUILT (`lenKey …`, `intToString …`) is allocation
-- the scan it replaced did not do: measure the aggregate before calling such a
-- site an improvement.  Neither CI perf arm sees a constant factor: the alloc arm
-- grades a growth ratio and the op arm counts `contains` steps.
--
-- `key x` is bound once (`let k`): Medaka is strict, so naming it in both the
-- membership test and the insert would build a built key twice for every kept
-- element.
--
-- A list of fewer than two elements has nothing to dedup, so it is returned as it
-- is and `key` is never called: most callers hold empty or singleton lists, and for
-- them the key projection is the whole cost.
export
dedupBy : (a -> String) -> List a -> List a
dedupBy _ [] = []
dedupBy _ (xs@[_]) = xs
dedupBy key xs
  | longerThan dedupScanLimit xs = dedupHashed key xs (Seen.new ())
  | otherwise = dedupScanned key xs []

-- The longest list `dedupBy` deduplicates by scanning.
dedupScanLimit : Int
dedupScanLimit = 8

longerThan : Int -> List a -> Bool
longerThan _ [] = False
longerThan n (_ :: rest) = n <= 0 || longerThan (n - 1) rest

dedupScanned : (a -> String) -> List a -> List String -> List a
dedupScanned _ [] _ = []
dedupScanned key (x :: xs) seen =
  let k = key x
  -- Bound: `dedupBy` sends at most `dedupScanLimit` elements here, so `seen` holds at most that many keys.
  -- lint-disable-next-line rule-list-as-set
  if contains k seen then
    dedupScanned key xs seen
  else
    x :: dedupScanned key xs (k :: seen)

dedupHashed : (a -> String) -> List a -> Seen.HashSet String -> List a
dedupHashed key xs0 seen = go xs0
  where
    go [] = []
    go (x :: xs) =
      let k = key x
      if Seen.has k seen then
        go xs
      else
        Seen.insertInPlace k seen
        x :: go xs

-- canonical for #242/#243: the String-identity specialization of `dedupBy`.
-- Kept so existing `dedup` callers are unchanged.
export
dedup : List String -> List String
dedup xs = dedupBy identity xs

-- #242: length-prefix a String field so COMPOSITE `dedupBy` keys concatenate
-- INJECTIVELY.  A bare separator (`a ++ "|" ++ b`) is not injective over two
-- unconstrained Strings — ("a|b", "c") and ("a", "b|c") collide, which would
-- silently merge two elements the naive `List`-scan clones kept distinct.
-- Length-prefixing makes the split point unambiguous for ANY content, so no
-- character has to be reserved.
export
lenKey : String -> String
lenKey s = "\{intToString (stringLength s)}:\{s}"

-- Split a list into its leading prefix and final element: Some (init, last),
-- or None for the empty list.  (Was duplicated byte-identically across ~10
-- entry mains.)
export
splitLast : List a -> Option (List a, a)
splitLast [] = None
splitLast [x] = Some ([], x)
splitLast (x :: rest) = map ((init, lst) => (x :: init, lst)) (splitLast rest)

-- minimal string escaping for the structural / diagnostic dumps (matches
-- dev/astdump.ml's esc_str and dev/diagdump.ml): backslash, quote, \n \t \r.
export
escStr : String -> String
escStr s = "\"" ++ stringConcat (escFrom (stringToChars s) 0) ++ "\""

-- Collect the per-character escapes into a list and let `stringConcat` join
-- them in one pass, rather than the old per-char `escOne c ++ escFrom …` that
-- re-copied the growing tail (O(n^2) in the escaped length).
escFrom : Array Char -> Int -> List String
escFrom cs i
  | i >= arrayLength cs = []
  | otherwise = escOne (arrayGetUnsafe i cs) :: escFrom cs (i + 1)

escOne : Char -> String
-- Escapes NUL and every other C0 control char rather than passing it through
-- raw. `escSOne` in compiler/tools/printer.mdk writes source text and escapes
-- more: every character a reader of the source cannot see. Neither may write
-- a raw control: a raw NUL in a `.mdk` file makes it binary to grep.
escOne c
  | c == '\\' = "\\\\"
  | c == '"' = "\\\""
  | c == '\n' = "\\n"
  | c == '\t' = "\\t"
  | c == '\r' = "\\r"
  | c == '\0' = "\\0"
  | charCode c < 32 = "\\u{\{escOneHex2 (charCode c)}}"
  | otherwise = charToStr c

-- Shared with the escapes of compiler/tools/printer.mdk, which imports it.
export
escOneHex2 : Int -> String
escOneHex2 b = escOneHexDigit (b / 16) ++ escOneHexDigit (b % 16)

escOneHexDigit : Int -> String
escOneHexDigit d
  | d < 10 = intToString d
  | d == 10 = "a"
  | d == 11 = "b"
  | d == 12 = "c"
  | d == 13 = "d"
  | d == 14 = "e"
  | otherwise = "f"

-- ── More generic list/option/string/int helpers ───────────────────────────

export
isEmptyL : List a -> Bool
isEmptyL [] = True
isEmptyL _ = False

export
isNonEmptyL : List a -> Bool
isNonEmptyL xs = not (isEmptyL xs)

export
eqStr : String -> String -> Bool
eqStr a b = a == b

-- The identity entry `(n, n)` for a name imported or re-exported unchanged.
export
selfBinding : String -> (String, String)
selfBinding n = (n, n)

export
filterList : (a -> Bool) -> List a -> List a
filterList _ [] = []
filterList p (x :: xs)
  | p x = x :: filterList p xs
  | otherwise = filterList p xs

export
initList : List a -> List a
initList [] = []
initList [_] = []
initList (x :: xs) = x :: initList xs

export
zipL : List a -> List b -> List (a, b)
zipL xs ys = zip xs ys

export
maxI : Int -> Int -> Int
-- Intentional: this IS the compiler's hot monomorphic Int max (AGENTS.md
-- anti-pattern: don't delegate hot inner-loop helpers to the dict-passed
-- prelude Ord method).
-- lint-disable-next-line rule-if-max-min
maxI a b = if a >= b then a else b

export
minI : Int -> Int -> Int
-- Intentional: see maxI above.
-- lint-disable-next-line rule-if-max-min
minI a b = if a <= b then a else b

-- Levenshtein edit distance between two strings (unit insert/delete/substitute
-- cost).  Classic two-row dynamic-programming over the target chars — O(|a|·|b|)
-- time, O(|b|) space.  Used by resolve.mdk to suggest a near "did you mean"
-- name for an unbound reference.
export
editDistance : String -> String -> Int
editDistance a b =
  let bs = arrCharList (stringToChars b) 0
  editLastInt
    (editLoop (arrCharList (stringToChars a) 0) bs 1 (editInitRow 0 bs))

-- stringToChars yields an Array Char; the DP below walks lists, so materialize
arrCharList : Array Char -> Int -> List Char
arrCharList cs i
  | i >= arrayLength cs = []
  | otherwise = arrayGetUnsafe i cs :: arrCharList cs (i + 1)

-- prev-row seed: [0, 1, 2, …, |bs|]
editInitRow : Int -> List Char -> List Int
editInitRow k [] = [k]
editInitRow k (_ :: cs) = k :: editInitRow (k + 1) cs

-- fold each source char over the previous row, producing the next row
editLoop : List Char -> List Char -> Int -> List Int -> List Int
editLoop [] _ _ prev = prev
editLoop (ac :: acs) bs i (p0 :: prest) =
  editLoop acs bs (i + 1) (i :: editRow ac bs i p0 prest)
editLoop (_ :: _) _ _ [] = []

-- build one new row: `left` = newRow[j-1], `diag` = prev[j-1], the rest of prev = prev[j..]
editRow : Char -> List Char -> Int -> Int -> List Int -> List Int
editRow ac (bc :: bcs) left diag (pj :: pjs) =
  let cost = if ac == bc then 0 else 1
  let v = minI (minI (left + 1) (pj + 1)) (diag + cost)
  v :: editRow ac bcs v pj pjs
editRow _ _ _ _ _ = []

editLastInt : List Int -> Int
editLastInt [] = 0
editLastInt [x] = x
editLastInt (_ :: xs) = editLastInt xs

-- prefix/suffix tests: (prefix/suffix, string) argument order.  `startsWith`
-- delegates to stdlib `string.startsWith` (aliased `stdStartsWith` to avoid
-- shadowing this export's own name) — stdlib's `stringSlice 0 (length prefix)
-- s == prefix` relies on `stringSlice`'s documented CLAMP behavior (core.mdk's
-- `impl Slice String`) to fall short of `prefix` in length whenever `prefix`
-- is longer than `s`, so the comparison still fails without a separate
-- length pre-check; verified equivalent to the old short-circuiting form.
export
startsWith : String -> String -> Bool
startsWith pre s = stdStartsWith pre s

-- The file-name suffix of a module's test sibling.
export
testFileSuffix : String
testFileSuffix = "_test.mdk"

export
endsWith : String -> String -> Bool
endsWith suf s =
  let n = stringLength s
  let k = stringLength suf
  k <= n && stringSlice (n - k) n s == suf

-- ── scheme-dump line head ────────────────────────────────────────────────
-- The name a `"name : scheme"` dump line binds: everything before the FIRST
-- " : " separator, or None when the line has none (e.g. a blank line).
--
-- An identifier can never contain a space, so this head is the ONLY name for
-- which `startsWith "\{name} : " line` could hold.  That lets a caller test
-- "does this line name one of my bindings?" with a single set lookup instead
-- of scanning every candidate name per line — see medaka_cli's userSchemeLines,
-- which was O(lines × names) before.  Linear in the line's length.
export
schemeLineName : String -> Option String
schemeLineName l = map (i => stringSlice 0 i l) (stringIndexOf " : " l)

export
mapOption : (a -> b) -> Option a -> Option b
mapOption _ None = None
mapOption f (Some x) = Some (f x)

export
orElseOpt : Option a -> Option a -> Option a
orElseOpt (Some x) _ = Some x
orElseOpt None y = y

-- Adds every name to a HashMap used as a set, in place.
export
insertNames : List String -> HashMap String Unit -> Unit
insertNames [] _ = ()
insertNames (n :: rest) s =
  insertInPlace n () s
  insertNames rest s

-- Sub-array of [lo, hi) as a char array.
arraySubChars : Array Char -> Int -> Int -> Array Char
arraySubChars chars lo hi =
  arrayMakeWith (hi - lo) (i => arrayGetUnsafe (lo + i) chars)

-- ── sorted-unique String list (insertion sort, dedups equal keys) ─────────
export
sortUniqS : List String -> List String
sortUniqS xs = sortUniqSGo xs []

sortUniqSGo : List String -> List String -> List String
sortUniqSGo [] acc = acc
sortUniqSGo (x :: xs) acc = sortUniqSGo xs (sortInsertS x acc)

sortInsertS : String -> List String -> List String
sortInsertS x [] = [x]
sortInsertS x (y :: ys) = match stringCompare x y
  Lt => x :: y :: ys
  Eq => y :: ys
  Gt => y :: sortInsertS x ys

-- ── UTF-8 byte width ──────────────────────────────────────────────────────
-- Content-Length frames count bytes; strings count codepoints — sum each
-- codepoint's encoded width.
export
utf8CharWidth : Int -> Int
utf8CharWidth cp
  | cp < 128 = 1
  | cp < 2048 = 2
  | cp < 65536 = 3
  | otherwise = 4

utf8LenGo : Array Char -> Int -> Int -> Int -> Int
utf8LenGo arr len i0 acc0 = go i0 acc0
  where
    go i acc
      | i >= len = acc
      | otherwise =
        go (i + 1) (acc + utf8CharWidth (charCode (arrayGetUnsafe i arr)))

export
utf8Len : String -> Int
utf8Len s =
  let arr = stringToChars s
  utf8LenGo arr (arrayLength arr) 0 0

-- ── Decimal-integer magnitude compare + overflow-checked parse ────────────
-- The 63-bit tagged `Int` (runtime/medaka_rt.c) traps on overflow, so a literal
-- consumer cannot detect an out-of-range value by parsing it — the arithmetic
-- stops the program.  These helpers work on the digit STRING instead: compare
-- magnitudes without arithmetic, and parse only after that compare proves the
-- value fits.  Both assume ASCII decimal digits '0'..'9' (`parseDecChecked` also
-- skips '_' group separators); neither validates non-digit input.

-- Index of the first significant digit (leading zeros skipped), but never past
-- the last char, so an all-zero string normalizes to a single "0".
decMagFirstSig : Array Char -> Int -> Int -> Int
decMagFirstSig cs n i0 = go i0
  where
    go i
      | i + 1 >= n = i
      | arrayGetUnsafe i cs == '0' = go (i + 1)
      | otherwise = i

decMagNorm : String -> String
decMagNorm s =
  let cs = stringToChars s
  let n = arrayLength cs
  stringFromChars (arraySubChars cs (decMagFirstSig cs n 0) n)

{- | Compare two decimal digit strings by numeric magnitude, ignoring leading
     zeros.  At equal significant length ASCII order coincides with numeric
     order, so this needs no arithmetic and therefore never overflows.

     > compareDecMag "42" "9"
     Gt
     > compareDecMag "007" "7"
     Eq
     > compareDecMag "123" "1230"
     Lt -}
export
compareDecMag : String -> String -> Ordering
compareDecMag a b =
  let na = decMagNorm a
  let nb = decMagNorm b
  let la = stringLength na
  let lb = stringLength nb
  if la < lb then Lt else if la > lb then Gt else stringCompare na nb

decDigitsNoUs : Array Char -> Int -> Int -> List Char
decDigitsNoUs cs n i0 = go i0
  where
    go i
      | i >= n = []
      | arrayGetUnsafe i cs == '_' = go (i + 1)
      | otherwise = arrayGetUnsafe i cs :: go (i + 1)

decFold : List Char -> Int -> Int
decFold [] acc = acc
decFold (c :: cs) acc = decFold cs (acc * 10 + (charCode c - 48))

{- | Parse a decimal integer string to `Int`, or `None` when its magnitude
     exceeds the positive `Int` maximum (2^62 - 1 = 4611686018427387903) — the
     range in which naive accumulation would overflow.  '_' group separators
     and leading zeros are accepted; the input is assumed ASCII digits otherwise.

     > parseDecChecked "1_000"
     Some 1000
     > parseDecChecked "007"
     Some 7
     > parseDecChecked "4611686018427387903"
     Some 4611686018427387903
     > parseDecChecked "4611686018427387904"
     None -}
export
parseDecChecked : String -> Option Int
-- This reads the digits of an integer literal, `_` separators included, which
-- `int.parse` refuses.
-- lint-disable-next-line rule-stdlib-reimpl
parseDecChecked s =
  let cs = stringToChars s
  let n = arrayLength cs
  let digs = decDigitsNoUs cs n 0
  let ds = stringFromChars (arrayFromList digs)
  if compareDecMag ds "4611686018427387903" == Gt then
    None
  else
    Some (decFold digs 0)

-- ── Canonical compiler-internal names ─────────────────────────────────────
-- Names produced in one stage and consumed in another (cross-module contract);
-- defined once here so the stages can't silently drift out of agreement.

-- The guard-desugar fallthrough sentinel: desugar emits `EVar fallthroughName`
-- as a non-exhaustive-match trap, eval binds it to a VFallthrough prim, and the
-- emitter intercepts it in emitApp.  All three MUST use the same string.  The
-- `$` makes it unspellable, so no user binder can hold or capture it.
export
fallthroughName : String
fallthroughName = "$fallthrough"

-- How stdlib/runtime.mdk spells the sentinel's extern declaration.  Desugar
-- renames that declaration to `fallthroughName`; a reader of the raw
-- runtime.mdk text applies `sentinelExternName` to match.
export
fallthroughExternDecl : String
fallthroughExternDecl = "__fallthrough__"

-- The generated reference desugar emits for `r := v`: the runtime's `setRef`
-- under a name no program can bind, so a user, imported, parameter or local
-- `setRef` leaves the write alone.  `setRefExternDecl` is how runtime.mdk
-- declares it.
export
setRefName : String
setRefName = "$setRef"

export
setRefExternDecl : String
setRefExternDecl = "__setRef__"

export
sentinelExternName : String -> String
sentinelExternName n =
  if n == fallthroughExternDecl then
    fallthroughName
  else if n == setRefExternDecl then
    setRefName
  else
    n

-- The runtime.mdk spelling of a generated extern name, `None` for any other
-- name: the reverse of `sentinelExternName`, so a message about a user
-- declaration of the generated name can quote what the user wrote.
export
generatedExternSpelling : String -> Option String
generatedExternSpelling n =
  if n == fallthroughName then
    Some fallthroughExternDecl
  else if n == setRefName then
    Some setRefExternDecl
  else
    None

-- Default head-tag for a None with no resolved type-constructor head; both the
-- interpreter (eval) and the IR lowering compute dispatch off it, so they must
-- agree on the literal.
export
noneHeadTag : String
noneHeadTag = "__none__"

-- Default a CLI verb's root list to the target file's own directory when none
-- were given on argv.
export
rootsOrDefault : String -> List String -> List String
rootsOrDefault target [] = [dirOf target]
rootsOrDefault _ roots = roots

-- A `U64` literal's 32-bit halves (`ast.LU64`) as 16 lowercase hexadecimal digits,
-- zero-padded, with no prefix: the one rendering every printer and emitter shares.
export
u64HalvesHex : Int -> Int -> String
u64HalvesHex hi lo = hexDigits 8 hi "" ++ hexDigits 8 lo ""

-- An `I64` literal's halves (`ast.LI64`, the two's complement pattern) as a
-- literal that spells the same value: `0x…` of the pattern when it is not
-- negative, and `-0x…` of the magnitude when it is.
export
i64HalvesLiteral : Int -> Int -> String
i64HalvesLiteral hi lo
  | hi < 2147483648 = "0x" ++ u64HalvesHex hi lo
  | otherwise =
    let mlo = (4294967296 - lo) % 4294967296
    let mhi = (4294967296 - hi - (if lo == 0 then 0 else 1)) % 4294967296
    "-0x" ++ u64HalvesHex mhi mlo

-- An `Int` as the halves of its 64-bit two's complement pattern (`ast.LI64`).
export
int64Halves : Int -> (Int, Int)
int64Halves n =
  let lo = (n % 4294967296 + 4294967296) % 4294967296
  let hi = ((n - lo) / 4294967296 % 4294967296 + 4294967296) % 4294967296
  (hi, lo)

hexDigits : Int -> Int -> String -> String
hexDigits 0 _ acc = acc
hexDigits k n acc =
  let d = n % 16
  hexDigits (k - 1) (n / 16) (stringSlice d (d + 1) "0123456789abcdef" ++ acc)

-- Whether `haystack` spells `w` as a word of its own, not inside a longer
-- identifier; `string.contains` has this signature and no boundary condition.
-- A left-to-right split skips only the occurrences that begin inside one it
-- kept; when `w` is made of identifier characters, none of those is a word of
-- its own, so the split misses none.
export
containsWord : String -> String -> Bool
-- lint-disable-next-line rule-stdlib-reimpl
containsWord w haystack = match split w haystack
  [] => False
  first :: rest => wordBefore w (endsIdent first) rest

-- Whether a copy of `w` in front of one of `pieces` is a word of its own, where
-- `leftIdent` says whether an identifier character precedes the first copy.  An
-- empty piece between two copies puts them side by side, so each one's
-- neighbour is the other's edge; an empty last piece is the end of the text.
wordBefore : String -> Bool -> List String -> Bool
wordBefore _ _ [] = False
wordBefore w leftIdent (piece :: rest) =
  let rightIdent =
    if piece /= "" then
      startsIdent piece
    else
      not (isEmpty rest) && startsIdent w
  let nextLeft = if piece /= "" then endsIdent piece else endsIdent w
  not leftIdent && not rightIdent || wordBefore w nextLeft rest

endsIdent : String -> Bool
endsIdent s =
  let n = stringLength s
  startsIdent (stringSlice (n - 1) n s)

startsIdent : String -> Bool
startsIdent s =
  let cs = stringToChars (stringSlice 0 1 s)
  arrayLength cs > 0 && isIdentChar (arrayGetUnsafe 0 cs)

-- The prelude's module id: the key of its row in a module order and the prefix its
-- definitions are mangled under.
export
preludeModuleId : String
preludeModuleId = "core"

export
envOr : String -> String -> <IO> String
envOr name dflt = match getEnv name
  Some v => if v == "" then dflt else v
  None => dflt
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "insertInPlace" false))))
(DUse false (UseAlias ("hash_set") "Seen"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "startsWith" false "stdStartsWith"))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DTypeSig true "contains" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "contains" (PWild (PList)) (EVar "False"))
(DFunDef false "contains" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "ys"))))))
(DTypeSig true "listLen" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listLen" ((PVar "xs")) (EApp (EApp (EVar "listLenFrom") (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "listLenFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "listLenFrom" ((PVar "n") (PList)) (EVar "n"))
(DFunDef false "listLenFrom" ((PVar "n") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "listLenFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "xs")))
(DTypeSig true "reverseL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseL" ((PVar "xs")) (EApp (EVar "reverse") (EVar "xs")))
(DTypeSig true "anyList" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "anyList" (PWild (PList)) (EVar "False"))
(DFunDef false "anyList" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EBinOp "||" (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "anyList") (EVar "p")) (EVar "xs"))))
(DTypeSig true "allList" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "allList" (PWild (PList)) (EVar "True"))
(DFunDef false "allList" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EBinOp "&&" (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "allList") (EVar "p")) (EVar "xs"))))
(DTypeSig true "lookupAssoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "b"))) (TyApp (TyCon "Option") (TyVar "b")))))
(DFunDef false "lookupAssoc" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupAssoc" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "k2")) (ELet false PWild (EApp (EVar "opBump") (ELit LUnit)) (EApp (EVar "Some") (EVar "v"))) (EIf (EVar "otherwise") (ELet false PWild (EApp (EVar "opBump") (ELit LUnit)) (EApp (EApp (EVar "lookupAssoc") (EVar "k")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dropAssoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "b"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "b"))))))
(DFunDef false "dropAssoc" (PWild (PList)) (EListLit))
(DFunDef false "dropAssoc" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "k2")) (EApp (EApp (EVar "dropAssoc") (EVar "k")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v")) (EApp (EApp (EVar "dropAssoc") (EVar "k")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "joinWith" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinWith" ((PVar "sep") (PVar "xs")) (EApp (EApp (EVar "join") (EVar "sep")) (EVar "xs")))
(DTypeSig true "joinNl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinNl" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "xs")))
(DTypeSig true "joinNonEmpty" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinNonEmpty" ((PLit (LString "")) (PVar "b")) (EVar "b"))
(DFunDef false "joinNonEmpty" ((PVar "a") (PLit (LString ""))) (EVar "a"))
(DFunDef false "joinNonEmpty" ((PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DTypeSig true "splitNl" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitNl" ((PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "splitNlGo") (EVar "chars")) (EApp (EVar "arrayLength") (EVar "chars"))) (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "splitNlGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitNlGo" ((PVar "chars") (PVar "n") (PVar "start0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "start") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "arraySubChars") (EVar "chars")) (EVar "start")) (EVar "n")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "::" (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "arraySubChars") (EVar "chars")) (EVar "start")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "start0")) (EVar "i0"))))
(DTypeSig true "splitOnChar" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitOnChar" ((PVar "sep") (PVar "s")) (EApp (EApp (EVar "split") (EApp (EVar "charToStr") (EVar "sep"))) (EVar "s")))
(DTypeSig true "joinDot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDot" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "xs")))
(DTypeSig true "dedupBy" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dedupBy" (PWild (PList)) (EListLit))
(DFunDef false "dedupBy" (PWild (PAs "xs" (PList PWild))) (EVar "xs"))
(DFunDef false "dedupBy" ((PVar "key") (PVar "xs")) (EIf (EApp (EApp (EVar "longerThan") (EVar "dedupScanLimit")) (EVar "xs")) (EApp (EApp (EApp (EVar "dedupHashed") (EVar "key")) (EVar "xs")) (EApp (EVar "Seen.new") (ELit LUnit))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dedupScanned") (EVar "key")) (EVar "xs")) (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dedupScanLimit" (TyCon "Int"))
(DFunDef false "dedupScanLimit" () (ELit (LInt 8)))
(DTypeSig false "longerThan" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "longerThan" (PWild (PList)) (EVar "False"))
(DFunDef false "longerThan" ((PVar "n") (PCons PWild (PVar "rest"))) (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "longerThan") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "dedupScanned" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dedupScanned" (PWild (PList) PWild) (EListLit))
(DFunDef false "dedupScanned" ((PVar "key") (PCons (PVar "x") (PVar "xs")) (PVar "seen")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "key") (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "k")) (EVar "seen")) (EApp (EApp (EApp (EVar "dedupScanned") (EVar "key")) (EVar "xs")) (EVar "seen")) (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "dedupScanned") (EVar "key")) (EVar "xs")) (EBinOp "::" (EVar "k") (EVar "seen"))))))))
(DTypeSig false "dedupHashed" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "Seen.HashSet") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dedupHashed" ((PVar "key") (PVar "xs0") (PVar "seen")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "key") (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "Seen.has") (EVar "k")) (EVar "seen")) (EApp (EVar "go") (EVar "xs")) (EBlock (DoExpr (EApp (EApp (EVar "Seen.insertInPlace") (EVar "k")) (EVar "seen"))) (DoExpr (EBinOp "::" (EVar "x") (EApp (EVar "go") (EVar "xs"))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "dedup" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dedup" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "identity")) (EVar "xs")))
(DTypeSig true "lenKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lenKey" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "s"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))
(DTypeSig true "splitLast" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "splitLast" ((PList)) (EVar "None"))
(DFunDef false "splitLast" ((PList (PVar "x"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "x"))))
(DFunDef false "splitLast" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "init") (PVar "lst"))) (ETuple (EBinOp "::" (EVar "x") (EVar "init")) (EVar "lst")))) (EApp (EVar "splitLast") (EVar "rest"))))
(DTypeSig true "escStr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStr" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escFrom") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))) (ELit (LString "\""))))
(DTypeSig false "escFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "escOne") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "escFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "escOne" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escOne" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\0"))) (ELit (LString "\\0")) (EIf (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EApp (EVar "charCode") (EVar "c"))))) (ELit (LString "}"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig true "escOneHex2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escOneHex2" ((PVar "b")) (EBinOp "++" (EApp (EVar "escOneHexDigit") (EBinOp "/" (EVar "b") (ELit (LInt 16)))) (EApp (EVar "escOneHexDigit") (EBinOp "%" (EVar "b") (ELit (LInt 16))))))
(DTypeSig false "escOneHexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escOneHexDigit" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 10))) (EApp (EVar "intToString") (EVar "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 10))) (ELit (LString "a")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 11))) (ELit (LString "b")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 12))) (ELit (LString "c")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 13))) (ELit (LString "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 14))) (ELit (LString "e")) (EIf (EVar "otherwise") (ELit (LString "f")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig true "isEmptyL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isEmptyL" ((PList)) (EVar "True"))
(DFunDef false "isEmptyL" (PWild) (EVar "False"))
(DTypeSig true "isNonEmptyL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isNonEmptyL" ((PVar "xs")) (EApp (EVar "not") (EApp (EVar "isEmptyL") (EVar "xs"))))
(DTypeSig true "eqStr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "eqStr" ((PVar "a") (PVar "b")) (EBinOp "==" (EVar "a") (EVar "b")))
(DTypeSig true "selfBinding" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "selfBinding" ((PVar "n")) (ETuple (EVar "n") (EVar "n")))
(DTypeSig true "filterList" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "filterList" (PWild (PList)) (EListLit))
(DFunDef false "filterList" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EVar "p") (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "filterList") (EVar "p")) (EVar "xs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterList") (EVar "p")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "initList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "initList" ((PList)) (EListLit))
(DFunDef false "initList" ((PList PWild)) (EListLit))
(DFunDef false "initList" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EVar "initList") (EVar "xs"))))
(DTypeSig true "zipL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))))))
(DFunDef false "zipL" ((PVar "xs") (PVar "ys")) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys")))
(DTypeSig true "maxI" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxI" ((PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (EVar "a") (EVar "b")))
(DTypeSig true "minI" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "minI" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EVar "a") (EVar "b")) (EVar "a") (EVar "b")))
(DTypeSig true "editDistance" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "editDistance" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "bs") (EApp (EApp (EVar "arrCharList") (EApp (EVar "stringToChars") (EVar "b"))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "editLastInt") (EApp (EApp (EApp (EApp (EVar "editLoop") (EApp (EApp (EVar "arrCharList") (EApp (EVar "stringToChars") (EVar "a"))) (ELit (LInt 0)))) (EVar "bs")) (ELit (LInt 1))) (EApp (EApp (EVar "editInitRow") (ELit (LInt 0))) (EVar "bs")))))))
(DTypeSig false "arrCharList" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "arrCharList" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EApp (EVar "arrCharList") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "editInitRow" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "editInitRow" ((PVar "k") (PList)) (EListLit (EVar "k")))
(DFunDef false "editInitRow" ((PVar "k") (PCons PWild (PVar "cs"))) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "editInitRow") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "cs"))))
(DTypeSig false "editLoop" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "editLoop" ((PList) PWild PWild (PVar "prev")) (EVar "prev"))
(DFunDef false "editLoop" ((PCons (PVar "ac") (PVar "acs")) (PVar "bs") (PVar "i") (PCons (PVar "p0") (PVar "prest"))) (EApp (EApp (EApp (EApp (EVar "editLoop") (EVar "acs")) (EVar "bs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EApp (EApp (EVar "editRow") (EVar "ac")) (EVar "bs")) (EVar "i")) (EVar "p0")) (EVar "prest")))))
(DFunDef false "editLoop" ((PCons PWild PWild) PWild PWild (PList)) (EListLit))
(DTypeSig false "editRow" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "editRow" ((PVar "ac") (PCons (PVar "bc") (PVar "bcs")) (PVar "left") (PVar "diag") (PCons (PVar "pj") (PVar "pjs"))) (EBlock (DoLet false false (PVar "cost") (EIf (EBinOp "==" (EVar "ac") (EVar "bc")) (ELit (LInt 0)) (ELit (LInt 1)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "minI") (EApp (EApp (EVar "minI") (EBinOp "+" (EVar "left") (ELit (LInt 1)))) (EBinOp "+" (EVar "pj") (ELit (LInt 1))))) (EBinOp "+" (EVar "diag") (EVar "cost")))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EApp (EApp (EApp (EApp (EVar "editRow") (EVar "ac")) (EVar "bcs")) (EVar "v")) (EVar "pj")) (EVar "pjs"))))))
(DFunDef false "editRow" (PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "editLastInt" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "editLastInt" ((PList)) (ELit (LInt 0)))
(DFunDef false "editLastInt" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "editLastInt" ((PCons PWild (PVar "xs"))) (EApp (EVar "editLastInt") (EVar "xs")))
(DTypeSig true "startsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "startsWith" ((PVar "pre") (PVar "s")) (EApp (EApp (EVar "stdStartsWith") (EVar "pre")) (EVar "s")))
(DTypeSig true "testFileSuffix" (TyCon "String"))
(DFunDef false "testFileSuffix" () (ELit (LString "_test.mdk")))
(DTypeSig true "endsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWith" ((PVar "suf") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "k") (EApp (EVar "stringLength") (EVar "suf"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (EVar "k") (EVar "n")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (EVar "k"))) (EVar "n")) (EVar "s")) (EVar "suf"))))))
(DTypeSig true "schemeLineName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "schemeLineName" ((PVar "l")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "l")))) (EApp (EApp (EVar "stringIndexOf") (ELit (LString " : "))) (EVar "l"))))
(DTypeSig true "mapOption" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "b")))))
(DFunDef false "mapOption" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "mapOption" ((PVar "f") (PCon "Some" (PVar "x"))) (EApp (EVar "Some") (EApp (EVar "f") (EVar "x"))))
(DTypeSig true "orElseOpt" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "orElseOpt" ((PCon "Some" (PVar "x")) PWild) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "orElseOpt" ((PCon "None") (PVar "y")) (EVar "y"))
(DTypeSig true "insertNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "insertNames" ((PList) PWild) (ELit LUnit))
(DFunDef false "insertNames" ((PCons (PVar "n") (PVar "rest")) (PVar "s")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "s"))) (DoExpr (EApp (EApp (EVar "insertNames") (EVar "rest")) (EVar "s")))))
(DTypeSig false "arraySubChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "arraySubChars" ((PVar "chars") (PVar "lo") (PVar "hi")) (EApp (EApp (EVar "arrayMakeWith") (EBinOp "-" (EVar "hi") (EVar "lo"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "lo") (EVar "i"))) (EVar "chars")))))
(DTypeSig true "sortUniqS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sortUniqS" ((PVar "xs")) (EApp (EApp (EVar "sortUniqSGo") (EVar "xs")) (EListLit)))
(DTypeSig false "sortUniqSGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sortUniqSGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "sortUniqSGo" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "sortUniqSGo") (EVar "xs")) (EApp (EApp (EVar "sortInsertS") (EVar "x")) (EVar "acc"))))
(DTypeSig false "sortInsertS" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sortInsertS" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "sortInsertS" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm (PCon "Eq") () (EBinOp "::" (EVar "y") (EVar "ys"))) (arm (PCon "Gt") () (EBinOp "::" (EVar "y") (EApp (EApp (EVar "sortInsertS") (EVar "x")) (EVar "ys"))))))
(DTypeSig true "utf8CharWidth" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "utf8CharWidth" ((PVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 128))) (ELit (LInt 1)) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 2048))) (ELit (LInt 2)) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 65536))) (ELit (LInt 3)) (EIf (EVar "otherwise") (ELit (LInt 4)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "utf8LenGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "utf8LenGo" ((PVar "arr") (PVar "len") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EApp (EVar "utf8CharWidth") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "utf8Len" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "utf8Len" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "utf8LenGo") (EVar "arr")) (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "decMagFirstSig" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "decMagFirstSig" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "0"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "decMagNorm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "decMagNorm" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "arraySubChars") (EVar "cs")) (EApp (EApp (EApp (EVar "decMagFirstSig") (EVar "cs")) (EVar "n")) (ELit (LInt 0)))) (EVar "n"))))))
(DTypeSig true "compareDecMag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Ordering"))))
(DFunDef false "compareDecMag" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "na") (EApp (EVar "decMagNorm") (EVar "a"))) (DoLet false false (PVar "nb") (EApp (EVar "decMagNorm") (EVar "b"))) (DoLet false false (PVar "la") (EApp (EVar "stringLength") (EVar "na"))) (DoLet false false (PVar "lb") (EApp (EVar "stringLength") (EVar "nb"))) (DoExpr (EIf (EBinOp "<" (EVar "la") (EVar "lb")) (EVar "Lt") (EIf (EBinOp ">" (EVar "la") (EVar "lb")) (EVar "Gt") (EApp (EApp (EVar "stringCompare") (EVar "na")) (EVar "nb")))))))
(DTypeSig false "decDigitsNoUs" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "decDigitsNoUs" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "_"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "decFold" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "decFold" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "decFold" ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EApp (EApp (EVar "decFold") (EVar "cs")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))))))
(DTypeSig true "parseDecChecked" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parseDecChecked" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoLet false false (PVar "digs") (EApp (EApp (EApp (EVar "decDigitsNoUs") (EVar "cs")) (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "ds") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EVar "digs")))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "compareDecMag") (EVar "ds")) (ELit (LString "4611686018427387903"))) (EVar "Gt")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "decFold") (EVar "digs")) (ELit (LInt 0))))))))
(DTypeSig true "fallthroughName" (TyCon "String"))
(DFunDef false "fallthroughName" () (ELit (LString "$fallthrough")))
(DTypeSig true "fallthroughExternDecl" (TyCon "String"))
(DFunDef false "fallthroughExternDecl" () (ELit (LString "__fallthrough__")))
(DTypeSig true "setRefName" (TyCon "String"))
(DFunDef false "setRefName" () (ELit (LString "$setRef")))
(DTypeSig true "setRefExternDecl" (TyCon "String"))
(DFunDef false "setRefExternDecl" () (ELit (LString "__setRef__")))
(DTypeSig true "sentinelExternName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sentinelExternName" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "fallthroughExternDecl")) (EVar "fallthroughName") (EIf (EBinOp "==" (EVar "n") (EVar "setRefExternDecl")) (EVar "setRefName") (EVar "n"))))
(DTypeSig true "generatedExternSpelling" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "generatedExternSpelling" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "fallthroughName")) (EApp (EVar "Some") (EVar "fallthroughExternDecl")) (EIf (EBinOp "==" (EVar "n") (EVar "setRefName")) (EApp (EVar "Some") (EVar "setRefExternDecl")) (EVar "None"))))
(DTypeSig true "noneHeadTag" (TyCon "String"))
(DFunDef false "noneHeadTag" () (ELit (LString "__none__")))
(DTypeSig true "rootsOrDefault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rootsOrDefault" ((PVar "target") (PList)) (EListLit (EApp (EVar "dirOf") (EVar "target"))))
(DFunDef false "rootsOrDefault" (PWild (PVar "roots")) (EVar "roots"))
(DTypeSig true "u64HalvesHex" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "u64HalvesHex" ((PVar "hi") (PVar "lo")) (EBinOp "++" (EApp (EApp (EApp (EVar "hexDigits") (ELit (LInt 8))) (EVar "hi")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "hexDigits") (ELit (LInt 8))) (EVar "lo")) (ELit (LString "")))))
(DTypeSig true "i64HalvesLiteral" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "i64HalvesLiteral" ((PVar "hi") (PVar "lo")) (EIf (EBinOp "<" (EVar "hi") (ELit (LInt 2147483648))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mlo") (EBinOp "%" (EBinOp "-" (ELit (LInt 4294967296)) (EVar "lo")) (ELit (LInt 4294967296)))) (DoLet false false (PVar "mhi") (EBinOp "%" (EBinOp "-" (EBinOp "-" (ELit (LInt 4294967296)) (EVar "hi")) (EIf (EBinOp "==" (EVar "lo") (ELit (LInt 0))) (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LInt 4294967296)))) (DoExpr (EBinOp "++" (ELit (LString "-0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "mhi")) (EVar "mlo"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "int64Halves" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "int64Halves" ((PVar "n")) (EBlock (DoLet false false (PVar "lo") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 4294967296))) (ELit (LInt 4294967296))) (ELit (LInt 4294967296)))) (DoLet false false (PVar "hi") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EBinOp "/" (EBinOp "-" (EVar "n") (EVar "lo")) (ELit (LInt 4294967296))) (ELit (LInt 4294967296))) (ELit (LInt 4294967296))) (ELit (LInt 4294967296)))) (DoExpr (ETuple (EVar "hi") (EVar "lo")))))
(DTypeSig false "hexDigits" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "hexDigits" ((PLit (LInt 0)) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "hexDigits" ((PVar "k") (PVar "n") (PVar "acc")) (EBlock (DoLet false false (PVar "d") (EBinOp "%" (EVar "n") (ELit (LInt 16)))) (DoExpr (EApp (EApp (EApp (EVar "hexDigits") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "/" (EVar "n") (ELit (LInt 16)))) (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdef"))) (EVar "acc"))))))
(DTypeSig true "containsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "containsWord" ((PVar "w") (PVar "haystack")) (EMatch (EApp (EApp (EVar "split") (EVar "w")) (EVar "haystack")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EApp (EVar "endsIdent") (EVar "first"))) (EVar "rest")))))
(DTypeSig false "wordBefore" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "wordBefore" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "wordBefore" ((PVar "w") (PVar "leftIdent") (PCons (PVar "piece") (PVar "rest"))) (EBlock (DoLet false false (PVar "rightIdent") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "startsIdent") (EVar "piece")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "rest"))) (EApp (EVar "startsIdent") (EVar "w"))))) (DoLet false false (PVar "nextLeft") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "endsIdent") (EVar "piece")) (EApp (EVar "endsIdent") (EVar "w")))) (DoExpr (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EVar "leftIdent")) (EApp (EVar "not") (EVar "rightIdent"))) (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EVar "nextLeft")) (EVar "rest"))))))
(DTypeSig false "endsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "startsIdent") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s"))))))
(DTypeSig false "startsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig true "preludeModuleId" (TyCon "String"))
(DFunDef false "preludeModuleId" () (ELit (LString "core")))
(DTypeSig true "envOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "envOr" ((PVar "name") (PVar "dflt")) (EMatch (EApp (EVar "getEnv") (EVar "name")) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (EVar "dflt") (EVar "v"))) (arm (PCon "None") () (EVar "dflt"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "insertInPlace" false))))
(DUse false (UseAlias ("hash_set") "Seen"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "startsWith" false "stdStartsWith"))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DTypeSig true "contains" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "contains" (PWild (PList)) (EVar "False"))
(DFunDef false "contains" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "ys"))))))
(DTypeSig true "listLen" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listLen" ((PVar "xs")) (EApp (EApp (EVar "listLenFrom") (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "listLenFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "listLenFrom" ((PVar "n") (PList)) (EVar "n"))
(DFunDef false "listLenFrom" ((PVar "n") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "listLenFrom") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "xs")))
(DTypeSig true "reverseL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseL" ((PVar "xs")) (EApp (EVar "reverse") (EVar "xs")))
(DTypeSig true "anyList" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "anyList" (PWild (PList)) (EVar "False"))
(DFunDef false "anyList" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EBinOp "||" (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "anyList") (EVar "p")) (EVar "xs"))))
(DTypeSig true "allList" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "allList" (PWild (PList)) (EVar "True"))
(DFunDef false "allList" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EBinOp "&&" (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "allList") (EVar "p")) (EVar "xs"))))
(DTypeSig true "lookupAssoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "b"))) (TyApp (TyCon "Option") (TyVar "b")))))
(DFunDef false "lookupAssoc" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupAssoc" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "k2")) (ELet false PWild (EApp (EVar "opBump") (ELit LUnit)) (EApp (EVar "Some") (EVar "v"))) (EIf (EVar "otherwise") (ELet false PWild (EApp (EVar "opBump") (ELit LUnit)) (EApp (EApp (EVar "lookupAssoc") (EVar "k")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dropAssoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "b"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "b"))))))
(DFunDef false "dropAssoc" (PWild (PList)) (EListLit))
(DFunDef false "dropAssoc" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "k2")) (EApp (EApp (EVar "dropAssoc") (EVar "k")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v")) (EApp (EApp (EVar "dropAssoc") (EVar "k")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "joinWith" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinWith" ((PVar "sep") (PVar "xs")) (EApp (EApp (EVar "join") (EVar "sep")) (EVar "xs")))
(DTypeSig true "joinNl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinNl" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "xs")))
(DTypeSig true "joinNonEmpty" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinNonEmpty" ((PLit (LString "")) (PVar "b")) (EVar "b"))
(DFunDef false "joinNonEmpty" ((PVar "a") (PLit (LString ""))) (EVar "a"))
(DFunDef false "joinNonEmpty" ((PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DTypeSig true "splitNl" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitNl" ((PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "splitNlGo") (EVar "chars")) (EApp (EVar "arrayLength") (EVar "chars"))) (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "splitNlGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitNlGo" ((PVar "chars") (PVar "n") (PVar "start0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "start") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "arraySubChars") (EVar "chars")) (EVar "start")) (EVar "n")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (ELit (LChar "\n"))) (EBinOp "::" (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "arraySubChars") (EVar "chars")) (EVar "start")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "start0")) (EVar "i0"))))
(DTypeSig true "splitOnChar" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitOnChar" ((PVar "sep") (PVar "s")) (EApp (EApp (EVar "split") (EApp (EVar "charToStr") (EVar "sep"))) (EVar "s")))
(DTypeSig true "joinDot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDot" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "xs")))
(DTypeSig true "dedupBy" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dedupBy" (PWild (PList)) (EListLit))
(DFunDef false "dedupBy" (PWild (PAs "xs" (PList PWild))) (EVar "xs"))
(DFunDef false "dedupBy" ((PVar "key") (PVar "xs")) (EIf (EApp (EApp (EVar "longerThan") (EVar "dedupScanLimit")) (EVar "xs")) (EApp (EApp (EApp (EVar "dedupHashed") (EVar "key")) (EVar "xs")) (EApp (EVar "Seen.new") (ELit LUnit))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dedupScanned") (EVar "key")) (EVar "xs")) (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dedupScanLimit" (TyCon "Int"))
(DFunDef false "dedupScanLimit" () (ELit (LInt 8)))
(DTypeSig false "longerThan" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "longerThan" (PWild (PList)) (EVar "False"))
(DFunDef false "longerThan" ((PVar "n") (PCons PWild (PVar "rest"))) (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "longerThan") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "dedupScanned" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dedupScanned" (PWild (PList) PWild) (EListLit))
(DFunDef false "dedupScanned" ((PVar "key") (PCons (PVar "x") (PVar "xs")) (PVar "seen")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "key") (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "k")) (EVar "seen")) (EApp (EApp (EApp (EVar "dedupScanned") (EVar "key")) (EVar "xs")) (EVar "seen")) (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "dedupScanned") (EVar "key")) (EVar "xs")) (EBinOp "::" (EVar "k") (EVar "seen"))))))))
(DTypeSig false "dedupHashed" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "Seen.HashSet") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dedupHashed" ((PVar "key") (PVar "xs0") (PVar "seen")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "key") (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "Seen.has") (EVar "k")) (EVar "seen")) (EApp (EVar "go") (EVar "xs")) (EBlock (DoExpr (EApp (EApp (EVar "Seen.insertInPlace") (EVar "k")) (EVar "seen"))) (DoExpr (EBinOp "::" (EVar "x") (EApp (EVar "go") (EVar "xs"))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "dedup" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dedup" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "identity")) (EVar "xs")))
(DTypeSig true "lenKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lenKey" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "s"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))
(DTypeSig true "splitLast" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "splitLast" ((PList)) (EVar "None"))
(DFunDef false "splitLast" ((PList (PVar "x"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "x"))))
(DFunDef false "splitLast" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "init") (PVar "lst"))) (ETuple (EBinOp "::" (EVar "x") (EVar "init")) (EVar "lst")))) (EApp (EVar "splitLast") (EVar "rest"))))
(DTypeSig true "escStr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStr" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escFrom") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))) (ELit (LString "\""))))
(DTypeSig false "escFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "escOne") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "escFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "escOne" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escOne" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\0"))) (ELit (LString "\\0")) (EIf (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "escOneHex2") (EApp (EVar "charCode") (EVar "c"))))) (ELit (LString "}"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig true "escOneHex2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escOneHex2" ((PVar "b")) (EBinOp "++" (EApp (EVar "escOneHexDigit") (EBinOp "/" (EVar "b") (ELit (LInt 16)))) (EApp (EVar "escOneHexDigit") (EBinOp "%" (EVar "b") (ELit (LInt 16))))))
(DTypeSig false "escOneHexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escOneHexDigit" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 10))) (EApp (EVar "intToString") (EVar "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 10))) (ELit (LString "a")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 11))) (ELit (LString "b")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 12))) (ELit (LString "c")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 13))) (ELit (LString "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 14))) (ELit (LString "e")) (EIf (EVar "otherwise") (ELit (LString "f")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig true "isEmptyL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isEmptyL" ((PList)) (EVar "True"))
(DFunDef false "isEmptyL" (PWild) (EVar "False"))
(DTypeSig true "isNonEmptyL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isNonEmptyL" ((PVar "xs")) (EApp (EVar "not") (EApp (EVar "isEmptyL") (EVar "xs"))))
(DTypeSig true "eqStr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "eqStr" ((PVar "a") (PVar "b")) (EBinOp "==" (EVar "a") (EVar "b")))
(DTypeSig true "selfBinding" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "selfBinding" ((PVar "n")) (ETuple (EVar "n") (EVar "n")))
(DTypeSig true "filterList" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "filterList" (PWild (PList)) (EListLit))
(DFunDef false "filterList" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EVar "p") (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "filterList") (EVar "p")) (EVar "xs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterList") (EVar "p")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "initList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "initList" ((PList)) (EListLit))
(DFunDef false "initList" ((PList PWild)) (EListLit))
(DFunDef false "initList" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EVar "initList") (EVar "xs"))))
(DTypeSig true "zipL" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))))))
(DFunDef false "zipL" ((PVar "xs") (PVar "ys")) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys")))
(DTypeSig true "maxI" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxI" ((PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (EVar "a") (EVar "b")))
(DTypeSig true "minI" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "minI" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EVar "a") (EVar "b")) (EVar "a") (EVar "b")))
(DTypeSig true "editDistance" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "editDistance" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "bs") (EApp (EApp (EVar "arrCharList") (EApp (EVar "stringToChars") (EVar "b"))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "editLastInt") (EApp (EApp (EApp (EApp (EVar "editLoop") (EApp (EApp (EVar "arrCharList") (EApp (EVar "stringToChars") (EVar "a"))) (ELit (LInt 0)))) (EVar "bs")) (ELit (LInt 1))) (EApp (EApp (EVar "editInitRow") (ELit (LInt 0))) (EVar "bs")))))))
(DTypeSig false "arrCharList" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))))
(DFunDef false "arrCharList" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EApp (EVar "arrCharList") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "editInitRow" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "editInitRow" ((PVar "k") (PList)) (EListLit (EVar "k")))
(DFunDef false "editInitRow" ((PVar "k") (PCons PWild (PVar "cs"))) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "editInitRow") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "cs"))))
(DTypeSig false "editLoop" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "editLoop" ((PList) PWild PWild (PVar "prev")) (EVar "prev"))
(DFunDef false "editLoop" ((PCons (PVar "ac") (PVar "acs")) (PVar "bs") (PVar "i") (PCons (PVar "p0") (PVar "prest"))) (EApp (EApp (EApp (EApp (EVar "editLoop") (EVar "acs")) (EVar "bs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EApp (EApp (EVar "editRow") (EVar "ac")) (EVar "bs")) (EVar "i")) (EVar "p0")) (EVar "prest")))))
(DFunDef false "editLoop" ((PCons PWild PWild) PWild PWild (PList)) (EListLit))
(DTypeSig false "editRow" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "editRow" ((PVar "ac") (PCons (PVar "bc") (PVar "bcs")) (PVar "left") (PVar "diag") (PCons (PVar "pj") (PVar "pjs"))) (EBlock (DoLet false false (PVar "cost") (EIf (EBinOp "==" (EVar "ac") (EVar "bc")) (ELit (LInt 0)) (ELit (LInt 1)))) (DoLet false false (PVar "v") (EApp (EApp (EVar "minI") (EApp (EApp (EVar "minI") (EBinOp "+" (EVar "left") (ELit (LInt 1)))) (EBinOp "+" (EVar "pj") (ELit (LInt 1))))) (EBinOp "+" (EVar "diag") (EVar "cost")))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EApp (EApp (EApp (EApp (EVar "editRow") (EVar "ac")) (EVar "bcs")) (EVar "v")) (EVar "pj")) (EVar "pjs"))))))
(DFunDef false "editRow" (PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "editLastInt" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "editLastInt" ((PList)) (ELit (LInt 0)))
(DFunDef false "editLastInt" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "editLastInt" ((PCons PWild (PVar "xs"))) (EApp (EVar "editLastInt") (EVar "xs")))
(DTypeSig true "startsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "startsWith" ((PVar "pre") (PVar "s")) (EApp (EApp (EVar "stdStartsWith") (EVar "pre")) (EVar "s")))
(DTypeSig true "testFileSuffix" (TyCon "String"))
(DFunDef false "testFileSuffix" () (ELit (LString "_test.mdk")))
(DTypeSig true "endsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWith" ((PVar "suf") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "k") (EApp (EVar "stringLength") (EVar "suf"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (EVar "k") (EVar "n")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (EVar "k"))) (EVar "n")) (EVar "s")) (EVar "suf"))))))
(DTypeSig true "schemeLineName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "schemeLineName" ((PVar "l")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "l")))) (EApp (EApp (EVar "stringIndexOf") (ELit (LString " : "))) (EVar "l"))))
(DTypeSig true "mapOption" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "b")))))
(DFunDef false "mapOption" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "mapOption" ((PVar "f") (PCon "Some" (PVar "x"))) (EApp (EVar "Some") (EApp (EVar "f") (EVar "x"))))
(DTypeSig true "orElseOpt" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "orElseOpt" ((PCon "Some" (PVar "x")) PWild) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "orElseOpt" ((PCon "None") (PVar "y")) (EVar "y"))
(DTypeSig true "insertNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "insertNames" ((PList) PWild) (ELit LUnit))
(DFunDef false "insertNames" ((PCons (PVar "n") (PVar "rest")) (PVar "s")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "s"))) (DoExpr (EApp (EApp (EVar "insertNames") (EVar "rest")) (EVar "s")))))
(DTypeSig false "arraySubChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "arraySubChars" ((PVar "chars") (PVar "lo") (PVar "hi")) (EApp (EApp (EVar "arrayMakeWith") (EBinOp "-" (EVar "hi") (EVar "lo"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "lo") (EVar "i"))) (EVar "chars")))))
(DTypeSig true "sortUniqS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sortUniqS" ((PVar "xs")) (EApp (EApp (EVar "sortUniqSGo") (EVar "xs")) (EListLit)))
(DTypeSig false "sortUniqSGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sortUniqSGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "sortUniqSGo" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "sortUniqSGo") (EVar "xs")) (EApp (EApp (EVar "sortInsertS") (EVar "x")) (EVar "acc"))))
(DTypeSig false "sortInsertS" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sortInsertS" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "sortInsertS" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm (PCon "Eq") () (EBinOp "::" (EVar "y") (EVar "ys"))) (arm (PCon "Gt") () (EBinOp "::" (EVar "y") (EApp (EApp (EVar "sortInsertS") (EVar "x")) (EVar "ys"))))))
(DTypeSig true "utf8CharWidth" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "utf8CharWidth" ((PVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 128))) (ELit (LInt 1)) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 2048))) (ELit (LInt 2)) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 65536))) (ELit (LInt 3)) (EIf (EVar "otherwise") (ELit (LInt 4)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "utf8LenGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "utf8LenGo" ((PVar "arr") (PVar "len") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EApp (EVar "utf8CharWidth") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "utf8Len" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "utf8Len" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "utf8LenGo") (EVar "arr")) (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "decMagFirstSig" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "decMagFirstSig" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EVar "i") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "0"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "decMagNorm" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "decMagNorm" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "arraySubChars") (EVar "cs")) (EApp (EApp (EApp (EVar "decMagFirstSig") (EVar "cs")) (EVar "n")) (ELit (LInt 0)))) (EVar "n"))))))
(DTypeSig true "compareDecMag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Ordering"))))
(DFunDef false "compareDecMag" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "na") (EApp (EVar "decMagNorm") (EVar "a"))) (DoLet false false (PVar "nb") (EApp (EVar "decMagNorm") (EVar "b"))) (DoLet false false (PVar "la") (EApp (EVar "stringLength") (EVar "na"))) (DoLet false false (PVar "lb") (EApp (EVar "stringLength") (EVar "nb"))) (DoExpr (EIf (EBinOp "<" (EVar "la") (EVar "lb")) (EVar "Lt") (EIf (EBinOp ">" (EVar "la") (EVar "lb")) (EVar "Gt") (EApp (EApp (EVar "stringCompare") (EVar "na")) (EVar "nb")))))))
(DTypeSig false "decDigitsNoUs" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "decDigitsNoUs" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "_"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "decFold" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "decFold" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "decFold" ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EApp (EApp (EVar "decFold") (EVar "cs")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))))))
(DTypeSig true "parseDecChecked" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parseDecChecked" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoLet false false (PVar "digs") (EApp (EApp (EApp (EVar "decDigitsNoUs") (EVar "cs")) (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "ds") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EVar "digs")))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "compareDecMag") (EVar "ds")) (ELit (LString "4611686018427387903"))) (EVar "Gt")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "decFold") (EVar "digs")) (ELit (LInt 0))))))))
(DTypeSig true "fallthroughName" (TyCon "String"))
(DFunDef false "fallthroughName" () (ELit (LString "$fallthrough")))
(DTypeSig true "fallthroughExternDecl" (TyCon "String"))
(DFunDef false "fallthroughExternDecl" () (ELit (LString "__fallthrough__")))
(DTypeSig true "setRefName" (TyCon "String"))
(DFunDef false "setRefName" () (ELit (LString "$setRef")))
(DTypeSig true "setRefExternDecl" (TyCon "String"))
(DFunDef false "setRefExternDecl" () (ELit (LString "__setRef__")))
(DTypeSig true "sentinelExternName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sentinelExternName" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "fallthroughExternDecl")) (EVar "fallthroughName") (EIf (EBinOp "==" (EVar "n") (EVar "setRefExternDecl")) (EVar "setRefName") (EVar "n"))))
(DTypeSig true "generatedExternSpelling" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "generatedExternSpelling" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "fallthroughName")) (EApp (EVar "Some") (EVar "fallthroughExternDecl")) (EIf (EBinOp "==" (EVar "n") (EVar "setRefName")) (EApp (EVar "Some") (EVar "setRefExternDecl")) (EVar "None"))))
(DTypeSig true "noneHeadTag" (TyCon "String"))
(DFunDef false "noneHeadTag" () (ELit (LString "__none__")))
(DTypeSig true "rootsOrDefault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rootsOrDefault" ((PVar "target") (PList)) (EListLit (EApp (EVar "dirOf") (EVar "target"))))
(DFunDef false "rootsOrDefault" (PWild (PVar "roots")) (EVar "roots"))
(DTypeSig true "u64HalvesHex" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "u64HalvesHex" ((PVar "hi") (PVar "lo")) (EBinOp "++" (EApp (EApp (EApp (EVar "hexDigits") (ELit (LInt 8))) (EVar "hi")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "hexDigits") (ELit (LInt 8))) (EVar "lo")) (ELit (LString "")))))
(DTypeSig true "i64HalvesLiteral" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "i64HalvesLiteral" ((PVar "hi") (PVar "lo")) (EIf (EBinOp "<" (EVar "hi") (ELit (LInt 2147483648))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mlo") (EBinOp "%" (EBinOp "-" (ELit (LInt 4294967296)) (EVar "lo")) (ELit (LInt 4294967296)))) (DoLet false false (PVar "mhi") (EBinOp "%" (EBinOp "-" (EBinOp "-" (ELit (LInt 4294967296)) (EVar "hi")) (EIf (EBinOp "==" (EVar "lo") (ELit (LInt 0))) (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LInt 4294967296)))) (DoExpr (EBinOp "++" (ELit (LString "-0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "mhi")) (EVar "mlo"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "int64Halves" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "int64Halves" ((PVar "n")) (EBlock (DoLet false false (PVar "lo") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 4294967296))) (ELit (LInt 4294967296))) (ELit (LInt 4294967296)))) (DoLet false false (PVar "hi") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EBinOp "/" (EBinOp "-" (EVar "n") (EVar "lo")) (ELit (LInt 4294967296))) (ELit (LInt 4294967296))) (ELit (LInt 4294967296))) (ELit (LInt 4294967296)))) (DoExpr (ETuple (EVar "hi") (EVar "lo")))))
(DTypeSig false "hexDigits" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "hexDigits" ((PLit (LInt 0)) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "hexDigits" ((PVar "k") (PVar "n") (PVar "acc")) (EBlock (DoLet false false (PVar "d") (EBinOp "%" (EVar "n") (ELit (LInt 16)))) (DoExpr (EApp (EApp (EApp (EVar "hexDigits") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "/" (EVar "n") (ELit (LInt 16)))) (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdef"))) (EVar "acc"))))))
(DTypeSig true "containsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "containsWord" ((PVar "w") (PVar "haystack")) (EMatch (EApp (EApp (EVar "split") (EVar "w")) (EVar "haystack")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EApp (EVar "endsIdent") (EVar "first"))) (EVar "rest")))))
(DTypeSig false "wordBefore" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "wordBefore" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "wordBefore" ((PVar "w") (PVar "leftIdent") (PCons (PVar "piece") (PVar "rest"))) (EBlock (DoLet false false (PVar "rightIdent") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "startsIdent") (EVar "piece")) (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "rest"))) (EApp (EVar "startsIdent") (EVar "w"))))) (DoLet false false (PVar "nextLeft") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "endsIdent") (EVar "piece")) (EApp (EVar "endsIdent") (EVar "w")))) (DoExpr (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EVar "leftIdent")) (EApp (EVar "not") (EVar "rightIdent"))) (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EVar "nextLeft")) (EVar "rest"))))))
(DTypeSig false "endsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "startsIdent") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s"))))))
(DTypeSig false "startsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig true "preludeModuleId" (TyCon "String"))
(DFunDef false "preludeModuleId" () (ELit (LString "core")))
(DTypeSig true "envOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "envOr" ((PVar "name") (PVar "dflt")) (EMatch (EApp (EVar "getEnv") (EVar "name")) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (EVar "dflt") (EVar "v"))) (arm (PCon "None") () (EVar "dflt"))))
