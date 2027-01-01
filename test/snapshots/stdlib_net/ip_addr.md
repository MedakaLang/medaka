# META
source_lines=371
stages=DESUGAR,MARK
# SOURCE
{- | IPv4 and IPv6 addresses.

   An `IpAddr` is an IPv4 address, 32 bits written as four decimal numbers
   (`192.168.0.1`), or an IPv6 address, 128 bits written as up to eight
   groups of hexadecimal digits with one run of zero groups shortened to
   `::` (`2001:db8::1`). `family` says which.

   `parse` reads the text form strictly. An IPv4 address is exactly four
   decimal fields from `0` to `255`, none with a leading zero, so the short,
   hexadecimal and octal-looking spellings that other parsers read in
   different ways are refused. `display` gives the one canonical text, with
   IPv6 in lowercase and its longest run of zero groups shortened, so two
   texts name the same address exactly when their renderings are equal.

   An IPv4-mapped IPv6 address (`::ffff:1.2.3.4`) is a value of its own,
   different from the IPv4 address inside it; `unmap` gives that address.
   The classifiers (`isLoopback`, `isPrivate` and the rest) answer for a
   mapped address as for the IPv4 address inside it.

   Addresses compare with every IPv4 address before every IPv6 address, and
   in numeric order within a family, which is the order of `toBytes`. -}

import bytes.{Bytes}
import bytes as B
import char.{code}
import int as Int
import list.{chunks, drop, replicate, take, takeWhile}
import string.{join, split, splitOnce}
import u8 as U8
import u16 as U16
import u32 as U32

-- | The version of an address.
public export data Family = V4 | V6 deriving (Eq, Ord, Debug)

{- | An IPv4 or an IPv6 address. Build one with `parse`, `v4`, `v6` or
   `fromBytes`. -}
export data IpAddr =
  | IpV4 U32
  | IpV6 U32 U32 U32 U32
  deriving (Eq, Ord, Hashable)

-- An IPv4 address is one 32-bit word; an IPv6 address is four, most
-- significant first. The constructor order puts every IPv4 address first,
-- so the derived `Ord` is the order of `toBytes` within a family.

-- # Construction

{- | The IPv4 address with these four octets, most significant first.

   > display (v4 192 168 0 1)
   "192.168.0.1" -}
export
v4 : U8 -> U8 -> U8 -> U8 -> IpAddr
v4 a b c d =
  IpV4
    (U32.truncate
      (((U8.toInt a * 256 + U8.toInt b) * 256 + U8.toInt c) * 256 + U8.toInt d))

{- | The IPv6 address with these eight groups, most significant first.

   > display (v6 0x2001 0xdb8 0 0 0 0 0 1)
   "2001:db8::1" -}
export
v6 : U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> IpAddr
v6 a b c d e f g h = IpV6 (word a b) (word c d) (word e f) (word g h)

word : U16 -> U16 -> U32
word hi lo = U32.truncate (U16.toInt hi * 65536 + U16.toInt lo)

{- | The address in `bs`, four bytes for IPv4 or sixteen for IPv6, most
   significant first.

   `None` for any other length.

   > map display (fromBytes (B.fromU8Array [|10, 0, 0, 1|]))
   Some "10.0.0.1" -}
export
fromBytes : Bytes -> Option IpAddr
fromBytes bs = match map wordOf (chunks 4 (toList (B.toArray bs)))
  [a] if B.length bs == 4 => Some (IpV4 a)
  [a, b, c, d] if B.length bs == 16 => Some (IpV6 a b c d)
  _ => None

wordOf : List Int -> U32
wordOf octets = U32.truncate (fold (acc o => acc * 256 + o) 0 octets)

{- | The address as 4 bytes for IPv4 or 16 for IPv6, most significant
   first.

   > B.length (toBytes loopbackV6)
   16 -}
export
toBytes : IpAddr -> Bytes
toBytes (IpV4 a) = U32.toBytesBE a
toBytes (IpV6 a b c d) = B.concat (map U32.toBytesBE [a, b, c, d])

{- | The address's version; an IPv4-mapped address is `V6`.

   > map family [v4 10 0 0 1, loopbackV6]
   [V4, V6] -}
export
family : IpAddr -> Family
family (IpV4 _) = V4
family (IpV6 _ _ _ _) = V6

{- | The IPv4 address inside an IPv4-mapped IPv6 address, `::ffff:a.b.c.d`.

   Any other address comes back unchanged.

   > display (unmap (v6 0 0 0 0 0 0xffff 0x0a00 1))
   "10.0.0.1" -}
export
unmap : IpAddr -> IpAddr
unmap (ip@(IpV6 a b c d)) = if isMappedPrefix a b c then IpV4 d else ip
unmap ip = ip

isMappedPrefix : U32 -> U32 -> U32 -> Bool
isMappedPrefix a b c = a == 0 && b == 0 && c == 0xffff

-- | The IPv4 loopback address, `127.0.0.1`.
export
loopbackV4 : IpAddr
loopbackV4 = IpV4 0x7f000001

-- | The IPv6 loopback address, `::1`.
export
loopbackV6 : IpAddr
loopbackV6 = IpV6 0 0 0 1

{- | The IPv4 unspecified address, `0.0.0.0`.

   A listener bound to it accepts on every interface.

   ```medaka
   import net as Net
   import net.ip_addr.{unspecifiedV4}

   -- Listens for clients on other machines as well as on this one.
   main =
     let greet = conn => Net.sendLine conn "hello"
     Net.withListener (display unspecifiedV4) 7000 (listener =>
         Net.serve listener greet)
       |> resultOrPanic "greeter"
   ``` -}
export
unspecifiedV4 : IpAddr
unspecifiedV4 = IpV4 0

-- | The IPv6 unspecified address `::`.
export
unspecifiedV6 : IpAddr
unspecifiedV6 = IpV6 0 0 0 0

-- # Parsing

{- | The address written in `s`, or `None`.

   IPv4 is exactly four decimal fields from `0` to `255` separated by `.`,
   with no leading zeros. IPv6 is up to eight groups of one to four
   hexadecimal digits in either case, at most one `::` standing for one or
   more zero groups, and optionally an IPv4 address in place of the last
   two groups. Nothing else is accepted: no surrounding space, no brackets,
   no zone suffix such as `%eth0`, no digits outside ASCII.

   > map display (parse "2001:DB8::0:1")
   Some "2001:db8::1"
   > parse "010.0.0.1"
   None -}
export
parse : String -> Option IpAddr
parse s =
  if String.length s > 45 || not (String.all isAddressChar s) then
    None
  else if String.contains ":" s then
    parseV6 s
  else
    map (n => IpV4 (U32.truncate n)) (quadValue s)

-- The longest valid text is 45 characters
-- (`ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255`). Checking the length and
-- the alphabet first keeps every later step short and ASCII-only.
isAddressChar : Char -> Bool
isAddressChar c = hexDigit c /= None || c == '.' || c == ':'

-- The 32-bit value of a dotted-quad text.
quadValue : String -> Option Int
quadValue s = match map octet (split "." s)
  [Some a, Some b, Some c, Some d] => Some (((a * 256 + b) * 256 + c) * 256 + d)
  _ => None

-- One decimal field from 0 to 255. Comparing with the canonical rendering
-- refuses a leading zero, a sign and any digit `Int.parse` reads beyond ASCII.
octet : String -> Option Int
octet t =
  flatMap
    (n => if n >= 0 && n <= 255 && display n == t then Some n else None)
    (Int.parse t)

parseV6 : String -> Option IpAddr
parseV6 s = match splitOnce "::" s
  None => flatMap fromGroups (groupsOf True s)
  Some (left, right) =>
    if String.contains "::" right then
      None
    else match (groupsOf False left, groupsOf True right)
      (Some l, Some r) if length l + length r <= 7 =>
        fromGroups (l ++ replicate (8 - length l - length r) 0 ++ r)
      _ => None

-- The 16-bit groups of one side of `::`. When `tailOk`, the last piece may
-- be a dotted quad, which counts as two groups.
groupsOf : Bool -> String -> Option (List Int)
groupsOf _ "" = Some []
groupsOf tailOk s = go (split ":" s)
  where
    go [] = Some []
    go [g] =
      if tailOk && String.contains "." g then
        map (v => [v / 65536, v % 65536]) (quadValue g)
      else
        map (x => [x]) (hexGroup g)
    go (g :: rest) = do
      x <- hexGroup g
      xs <- go rest
      Some (x :: xs)

hexGroup : String -> Option Int
hexGroup g =
  let cs = String.chars g
  if length cs < 1 || length cs > 4 then
    None
  else
    map (ds => fold (acc d => acc * 16 + d) 0 ds) (traverse hexDigit cs)

-- The value of one ASCII hexadecimal digit, either case.
hexDigit : Char -> Option Int
hexDigit c =
  let n = code c
  if n >= 48 && n <= 57 then
    Some (n - 48)
  else if n >= 97 && n <= 102 then
    Some (n - 87)
  else if n >= 65 && n <= 70 then
    Some (n - 55)
  else
    None

fromGroups : List Int -> Option IpAddr
fromGroups [a, b, c, d, e, f, g, h] =
  Some (IpV6 (pair a b) (pair c d) (pair e f) (pair g h))
fromGroups _ = None

pair : Int -> Int -> U32
pair hi lo = U32.truncate (hi * 65536 + lo)

-- # Classification

{- | Whether the address is the unspecified address, `0.0.0.0` or `::`.

   > isUnspecified unspecifiedV6
   True -}
export
isUnspecified : IpAddr -> Bool
isUnspecified ip = match unmap ip
  IpV4 a => a == 0
  IpV6 a b c d => a == 0 && b == 0 && c == 0 && d == 0

{- | Whether the address is a loopback address, in `127.0.0.0/8` or `::1`.

   > isLoopback (v4 127 0 0 53)
   True -}
export
isLoopback : IpAddr -> Bool
isLoopback ip = match unmap ip
  IpV4 a => inRange a 0x7f000000 8
  IpV6 a b c d => a == 0 && b == 0 && c == 0 && d == 1

{- | Whether the address is private: in `10.0.0.0/8`, `172.16.0.0/12` or
   `192.168.0.0/16`, or a unique local IPv6 address in `fc00::/7`.

   > map isPrivate (parse "192.168.1.10")
   Some True -}
export
isPrivate : IpAddr -> Bool
isPrivate ip = match unmap ip
  IpV4 a =>
    inRange a 0x0a000000 8 || inRange a 0xac100000 12 || inRange a 0xc0a80000 16
  IpV6 a _ _ _ => inRange a 0xfc000000 7

{- | Whether the address is link-local, in `169.254.0.0/16` or `fe80::/10`.

   > map isLinkLocal (parse "169.254.10.1")
   Some True -}
export
isLinkLocal : IpAddr -> Bool
isLinkLocal ip = match unmap ip
  IpV4 a => inRange a 0xa9fe0000 16
  IpV6 a _ _ _ => inRange a 0xfe800000 10

{- | Whether the address is multicast, in `224.0.0.0/4` or `ff00::/8`.

   > map isMulticast (parse "224.0.0.251")
   Some True -}
export
isMulticast : IpAddr -> Bool
isMulticast ip = match unmap ip
  IpV4 a => inRange a 0xe0000000 4
  IpV6 a _ _ _ => inRange a 0xff000000 8

-- | Whether the address is the IPv4 broadcast address, `255.255.255.255`.
export
isBroadcast : IpAddr -> Bool
isBroadcast ip = match unmap ip
  IpV4 a => a == 0xffffffff
  IpV6 _ _ _ _ => False

-- Whether the 32-bit word agrees with `start` in its first `bits` bits.
inRange : U32 -> U32 -> Int -> Bool
inRange w start bits =
  U32.shiftRight w (32 - bits) == U32.shiftRight start (32 - bits)

-- # Rendering

-- RFC 5952: lowercase hex, no leading zeros in a group, the longest run of
-- two or more zero groups shortened to `::` (the first on a tie). Only an
-- IPv4-mapped address takes a dotted tail.
render : IpAddr -> String
render (IpV4 a) = renderV4 a
render (IpV6 a b c d) =
  if isMappedPrefix a b c then
    "::ffff:" ++ renderV4 d
  else
    renderGroups (flatMap halves [a, b, c, d])

renderV4 : U32 -> String
renderV4 w =
  let n = U32.toInt w
  "\{n / 16777216}.\{n / 65536 % 256}.\{n / 256 % 256}.\{n % 256}"

halves : U32 -> List Int
halves w = [U32.toInt w / 65536, U32.toInt w % 65536]

renderGroups : List Int -> String
renderGroups gs = match longestZeroRun gs
  None => hexGroups gs
  Some (start, len) =>
    "\{hexGroups (take start gs)}::\{hexGroups (drop (start + len) gs)}"

hexGroups : List Int -> String
hexGroups gs = join ":" (map (g => optionOr "0" (Int.toStringRadix 16 g)) gs)

-- The start and length of the longest run of two or more zero groups, the
-- first on a tie. A run that starts inside a longer one is shorter, so it
-- never replaces it.
longestZeroRun : List Int -> Option (Int, Int)
longestZeroRun gs = fold pick None [0..=7]
  where
    pick best i =
      let len = length (takeWhile (== 0) (drop i gs))
      match best
        Some (_, bestLen) if len <= bestLen => best
        _ => if len >= 2 then Some (i, len) else best

-- # Instances

export impl Display IpAddr where
  display ip = render ip

export impl Debug IpAddr where
  debug ip = "IpAddr \{render ip}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("char") ((mem "code" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "chunks" false) (mem "drop" false) (mem "replicate" false) (mem "take" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "splitOnce" false))))
(DUse false (UseAlias ("string") "String"))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DUse false (UseAlias ("u32") "U32"))
(DData Public "Family" () ((variant "V4" (ConPos)) (variant "V6" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Family")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "V4") (PCon "V4")) () (EVar "True")) (arm (PTuple (PCon "V6") (PCon "V6")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Family")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "V4") (PCon "V4")) () (EVar "Eq")) (arm (PTuple (PCon "V4") (PCon "V6")) () (EVar "Lt")) (arm (PTuple (PCon "V6") (PCon "V4")) () (EVar "Gt")) (arm (PTuple (PCon "V6") (PCon "V6")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Family")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "V4") () (ELit (LString "V4"))) (arm (PCon "V6") () (ELit (LString "V6")))))))
(DData Abstract "IpAddr" () ((variant "IpV4" (ConPos (TyCon "U32"))) (variant "IpV6" (ConPos (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")))) ())
(DImpl true "Eq" ((TyCon "IpAddr")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpV4" (PVar "$der$a0")) (PCon "IpV4" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "IpV6" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "IpAddr")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpV4" (PVar "$der$a0")) (PCon "IpV4" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "IpV4" (PVar "$der$a0")) (PCon "IpV6" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EVar "Lt")) (arm (PTuple (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "IpV4" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "IpV6" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a3")) (EVar "$der$b3"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Hashable" ((TyCon "IpAddr")) () ((im "hash" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IpV4" (PVar "$der$a0")) () (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 0))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (arm (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 1))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (EApp (EVar "$core.hash") (EVar "$der$a1")))) (EApp (EVar "$core.hash") (EVar "$der$a2")))) (EApp (EVar "$core.hash") (EVar "$der$a3"))))))))
(DTypeSig true "v4" (TyFun (TyCon "U8") (TyFun (TyCon "U8") (TyFun (TyCon "U8") (TyFun (TyCon "U8") (TyCon "IpAddr"))))))
(DFunDef false "v4" ((PVar "a") (PVar "b") (PVar "c") (PVar "d")) (EApp (EVar "IpV4") (EApp (EVar "U32.truncate") (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EApp (EVar "U8.toInt") (EVar "a")) (ELit (LInt 256))) (EApp (EVar "U8.toInt") (EVar "b"))) (ELit (LInt 256))) (EApp (EVar "U8.toInt") (EVar "c"))) (ELit (LInt 256))) (EApp (EVar "U8.toInt") (EVar "d"))))))
(DTypeSig true "v6" (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyCon "IpAddr"))))))))))
(DFunDef false "v6" ((PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f") (PVar "g") (PVar "h")) (EApp (EApp (EApp (EApp (EVar "IpV6") (EApp (EApp (EVar "word") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "word") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "word") (EVar "e")) (EVar "f"))) (EApp (EApp (EVar "word") (EVar "g")) (EVar "h"))))
(DTypeSig false "word" (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyCon "U32"))))
(DFunDef false "word" ((PVar "hi") (PVar "lo")) (EApp (EVar "U32.truncate") (EBinOp "+" (EBinOp "*" (EApp (EVar "U16.toInt") (EVar "hi")) (ELit (LInt 65536))) (EApp (EVar "U16.toInt") (EVar "lo")))))
(DTypeSig true "fromBytes" (TyFun (TyCon "Bytes") (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "fromBytes" ((PVar "bs")) (EMatch (EApp (EApp (EVar "map") (EVar "wordOf")) (EApp (EApp (EVar "chunks") (ELit (LInt 4))) (EApp (EVar "toList") (EApp (EVar "B.toArray") (EVar "bs"))))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 4))))) (EApp (EVar "Some") (EApp (EVar "IpV4") (EVar "a")))) (arm (PList (PVar "a") (PVar "b") (PVar "c") (PVar "d")) ((GBool (EBinOp "==" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 16))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "IpV6") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))) (arm PWild () (EVar "None"))))
(DTypeSig false "wordOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "U32")))
(DFunDef false "wordOf" ((PVar "octets")) (EApp (EVar "U32.truncate") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "o")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EVar "o")))) (ELit (LInt 0))) (EVar "octets"))))
(DTypeSig true "toBytes" (TyFun (TyCon "IpAddr") (TyCon "Bytes")))
(DFunDef false "toBytes" ((PCon "IpV4" (PVar "a"))) (EApp (EVar "U32.toBytesBE") (EVar "a")))
(DFunDef false "toBytes" ((PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EVar "B.concat") (EApp (EApp (EVar "map") (EVar "U32.toBytesBE")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d")))))
(DTypeSig true "family" (TyFun (TyCon "IpAddr") (TyCon "Family")))
(DFunDef false "family" ((PCon "IpV4" PWild)) (EVar "V4"))
(DFunDef false "family" ((PCon "IpV6" PWild PWild PWild PWild)) (EVar "V6"))
(DTypeSig true "unmap" (TyFun (TyCon "IpAddr") (TyCon "IpAddr")))
(DFunDef false "unmap" ((PAs "ip" (PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EIf (EApp (EApp (EApp (EVar "isMappedPrefix") (EVar "a")) (EVar "b")) (EVar "c")) (EApp (EVar "IpV4") (EVar "d")) (EVar "ip")))
(DFunDef false "unmap" ((PVar "ip")) (EVar "ip"))
(DTypeSig false "isMappedPrefix" (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyCon "Bool")))))
(DFunDef false "isMappedPrefix" ((PVar "a") (PVar "b") (PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LInt 0)))) (EBinOp "==" (EVar "c") (ELit (LInt 65535)))))
(DTypeSig true "loopbackV4" (TyCon "IpAddr"))
(DFunDef false "loopbackV4" () (EApp (EVar "IpV4") (ELit (LInt 2130706433))))
(DTypeSig true "loopbackV6" (TyCon "IpAddr"))
(DFunDef false "loopbackV6" () (EApp (EApp (EApp (EApp (EVar "IpV6") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))
(DTypeSig true "unspecifiedV4" (TyCon "IpAddr"))
(DFunDef false "unspecifiedV4" () (EApp (EVar "IpV4") (ELit (LInt 0))))
(DTypeSig true "unspecifiedV6" (TyCon "IpAddr"))
(DFunDef false "unspecifiedV6" () (EApp (EApp (EApp (EApp (EVar "IpV6") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "parse" ((PVar "s")) (EIf (EBinOp "||" (EBinOp ">" (EApp (EVar "String.length") (EVar "s")) (ELit (LInt 45))) (EApp (EVar "not") (EApp (EApp (EVar "String.all") (EVar "isAddressChar")) (EVar "s")))) (EVar "None") (EIf (EApp (EApp (EVar "String.contains") (ELit (LString ":"))) (EVar "s")) (EApp (EVar "parseV6") (EVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "IpV4") (EApp (EVar "U32.truncate") (EVar "n"))))) (EApp (EVar "quadValue") (EVar "s"))))))
(DTypeSig false "isAddressChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAddressChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "hexDigit") (EVar "c")) (EVar "None")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar ":")))))
(DTypeSig false "quadValue" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "quadValue" ((PVar "s")) (EMatch (EApp (EApp (EVar "map") (EVar "octet")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "s"))) (arm (PList (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "Some" (PVar "c")) (PCon "Some" (PVar "d"))) () (EApp (EVar "Some") (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EVar "a") (ELit (LInt 256))) (EVar "b")) (ELit (LInt 256))) (EVar "c")) (ELit (LInt 256))) (EVar "d")))) (arm PWild () (EVar "None"))))
(DTypeSig false "octet" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "octet" ((PVar "t")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 255)))) (EBinOp "==" (EApp (EVar "display") (EVar "n")) (EVar "t"))) (EApp (EVar "Some") (EVar "n")) (EVar "None")))) (EApp (EVar "Int.parse") (EVar "t"))))
(DTypeSig false "parseV6" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "parseV6" ((PVar "s")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "::"))) (EVar "s")) (arm (PCon "None") () (EApp (EApp (EVar "flatMap") (EVar "fromGroups")) (EApp (EApp (EVar "groupsOf") (EVar "True")) (EVar "s")))) (arm (PCon "Some" (PTuple (PVar "left") (PVar "right"))) () (EIf (EApp (EApp (EVar "String.contains") (ELit (LString "::"))) (EVar "right")) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "groupsOf") (EVar "False")) (EVar "left")) (EApp (EApp (EVar "groupsOf") (EVar "True")) (EVar "right"))) (arm (PTuple (PCon "Some" (PVar "l")) (PCon "Some" (PVar "r"))) ((GBool (EBinOp "<=" (EBinOp "+" (EApp (EVar "length") (EVar "l")) (EApp (EVar "length") (EVar "r"))) (ELit (LInt 7))))) (EApp (EVar "fromGroups") (EBinOp "++" (EBinOp "++" (EVar "l") (EApp (EApp (EVar "replicate") (EBinOp "-" (EBinOp "-" (ELit (LInt 8)) (EApp (EVar "length") (EVar "l"))) (EApp (EVar "length") (EVar "r")))) (ELit (LInt 0)))) (EVar "r")))) (arm PWild () (EVar "None")))))))
(DTypeSig false "groupsOf" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "groupsOf" (PWild (PLit (LString ""))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "groupsOf" ((PVar "tailOk") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PList (PVar "g"))) (EIf (EBinOp "&&" (EVar "tailOk") (EApp (EApp (EVar "String.contains") (ELit (LString "."))) (EVar "g"))) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EListLit (EBinOp "/" (EVar "v") (ELit (LInt 65536))) (EBinOp "%" (EVar "v") (ELit (LInt 65536)))))) (EApp (EVar "quadValue") (EVar "g"))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EApp (EVar "hexGroup") (EVar "g"))))) (clause ((PCons (PVar "g") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexGroup") (EVar "g"))) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "xs")) (EApp (EVar "Some") (EBinOp "::" (EVar "x") (EVar "xs")))))))))) (EApp (EVar "go") (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "s")))))
(DTypeSig false "hexGroup" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexGroup" ((PVar "g")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "String.chars") (EVar "g"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "length") (EVar "cs")) (ELit (LInt 1))) (EBinOp ">" (EApp (EVar "length") (EVar "cs")) (ELit (LInt 4)))) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "ds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "d")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "d")))) (ELit (LInt 0))) (EVar "ds")))) (EApp (EApp (EVar "traverse") (EVar "hexDigit")) (EVar "cs")))))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexDigit" ((PVar "c")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "code") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 48))) (EBinOp "<=" (EVar "n") (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 97))) (EBinOp "<=" (EVar "n") (ELit (LInt 102)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65))) (EBinOp "<=" (EVar "n") (ELit (LInt 70)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 55)))) (EVar "None")))))))
(DTypeSig false "fromGroups" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "fromGroups" ((PList (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f") (PVar "g") (PVar "h"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "IpV6") (EApp (EApp (EVar "pair") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "pair") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "pair") (EVar "e")) (EVar "f"))) (EApp (EApp (EVar "pair") (EVar "g")) (EVar "h")))))
(DFunDef false "fromGroups" (PWild) (EVar "None"))
(DTypeSig false "pair" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "U32"))))
(DFunDef false "pair" ((PVar "hi") (PVar "lo")) (EApp (EVar "U32.truncate") (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 65536))) (EVar "lo"))))
(DTypeSig true "isUnspecified" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isUnspecified" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EBinOp "==" (EVar "a") (ELit (LInt 0)))) (arm (PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LInt 0)))) (EBinOp "==" (EVar "c") (ELit (LInt 0)))) (EBinOp "==" (EVar "d") (ELit (LInt 0)))))))
(DTypeSig true "isLoopback" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isLoopback" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 2130706432))) (ELit (LInt 8)))) (arm (PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LInt 0)))) (EBinOp "==" (EVar "c") (ELit (LInt 0)))) (EBinOp "==" (EVar "d") (ELit (LInt 1)))))))
(DTypeSig true "isPrivate" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isPrivate" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 167772160))) (ELit (LInt 8))) (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 2886729728))) (ELit (LInt 12)))) (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 3232235520))) (ELit (LInt 16))))) (arm (PCon "IpV6" (PVar "a") PWild PWild PWild) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 4227858432))) (ELit (LInt 7))))))
(DTypeSig true "isLinkLocal" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isLinkLocal" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 2851995648))) (ELit (LInt 16)))) (arm (PCon "IpV6" (PVar "a") PWild PWild PWild) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 4269801472))) (ELit (LInt 10))))))
(DTypeSig true "isMulticast" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isMulticast" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 3758096384))) (ELit (LInt 4)))) (arm (PCon "IpV6" (PVar "a") PWild PWild PWild) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 4278190080))) (ELit (LInt 8))))))
(DTypeSig true "isBroadcast" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isBroadcast" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EBinOp "==" (EVar "a") (ELit (LInt 4294967295)))) (arm (PCon "IpV6" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "inRange" (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inRange" ((PVar "w") (PVar "start") (PVar "bits")) (EBinOp "==" (EApp (EApp (EVar "U32.shiftRight") (EVar "w")) (EBinOp "-" (ELit (LInt 32)) (EVar "bits"))) (EApp (EApp (EVar "U32.shiftRight") (EVar "start")) (EBinOp "-" (ELit (LInt 32)) (EVar "bits")))))
(DTypeSig false "render" (TyFun (TyCon "IpAddr") (TyCon "String")))
(DFunDef false "render" ((PCon "IpV4" (PVar "a"))) (EApp (EVar "renderV4") (EVar "a")))
(DFunDef false "render" ((PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EIf (EApp (EApp (EApp (EVar "isMappedPrefix") (EVar "a")) (EVar "b")) (EVar "c")) (EBinOp "++" (ELit (LString "::ffff:")) (EApp (EVar "renderV4") (EVar "d"))) (EApp (EVar "renderGroups") (EApp (EApp (EVar "flatMap") (EVar "halves")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d"))))))
(DTypeSig false "renderV4" (TyFun (TyCon "U32") (TyCon "String")))
(DFunDef false "renderV4" ((PVar "w")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U32.toInt") (EVar "w"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "/" (EVar "n") (ELit (LInt 16777216))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "%" (EBinOp "/" (EVar "n") (ELit (LInt 65536))) (ELit (LInt 256))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "%" (EBinOp "/" (EVar "n") (ELit (LInt 256))) (ELit (LInt 256))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "%" (EVar "n") (ELit (LInt 256))))) (ELit (LString ""))))))
(DTypeSig false "halves" (TyFun (TyCon "U32") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "halves" ((PVar "w")) (EListLit (EBinOp "/" (EApp (EVar "U32.toInt") (EVar "w")) (ELit (LInt 65536))) (EBinOp "%" (EApp (EVar "U32.toInt") (EVar "w")) (ELit (LInt 65536)))))
(DTypeSig false "renderGroups" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "renderGroups" ((PVar "gs")) (EMatch (EApp (EVar "longestZeroRun") (EVar "gs")) (arm (PCon "None") () (EApp (EVar "hexGroups") (EVar "gs"))) (arm (PCon "Some" (PTuple (PVar "start") (PVar "len"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hexGroups") (EApp (EApp (EVar "take") (EVar "start")) (EVar "gs"))))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EApp (EVar "hexGroups") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "start") (EVar "len"))) (EVar "gs"))))) (ELit (LString ""))))))
(DTypeSig false "hexGroups" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "hexGroups" ((PVar "gs")) (EApp (EApp (EVar "join") (ELit (LString ":"))) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EApp (EApp (EVar "optionOr") (ELit (LString "0"))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 16))) (EVar "g"))))) (EVar "gs"))))
(DTypeSig false "longestZeroRun" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "longestZeroRun" ((PVar "gs")) (ELetGroup ((lgb "pick" (clause ((PVar "best") (PVar "i")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "length") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "gs"))))) (DoExpr (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "bestLen"))) ((GBool (EBinOp "<=" (EVar "len") (EVar "bestLen")))) (EVar "best")) (arm PWild () (EIf (EBinOp ">=" (EVar "len") (ELit (LInt 2))) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "len"))) (EVar "best"))))))))) (EApp (EApp (EApp (EVar "fold") (EVar "pick")) (EVar "None")) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true))))
(DImpl true "Display" ((TyCon "IpAddr")) () ((im "display" ((PVar "ip")) (EApp (EVar "render") (EVar "ip")))))
(DImpl true "Debug" ((TyCon "IpAddr")) () ((im "debug" ((PVar "ip")) (EBinOp "++" (EBinOp "++" (ELit (LString "IpAddr ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "ip")))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("char") ((mem "code" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "chunks" false) (mem "drop" false) (mem "replicate" false) (mem "take" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "splitOnce" false))))
(DUse false (UseAlias ("string") "String"))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DUse false (UseAlias ("u32") "U32"))
(DData Public "Family" () ((variant "V4" (ConPos)) (variant "V6" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Family")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "V4") (PCon "V4")) () (EVar "True")) (arm (PTuple (PCon "V6") (PCon "V6")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Family")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "V4") (PCon "V4")) () (EVar "Eq")) (arm (PTuple (PCon "V4") (PCon "V6")) () (EVar "Lt")) (arm (PTuple (PCon "V6") (PCon "V4")) () (EVar "Gt")) (arm (PTuple (PCon "V6") (PCon "V6")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Family")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "V4") () (ELit (LString "V4"))) (arm (PCon "V6") () (ELit (LString "V6")))))))
(DData Abstract "IpAddr" () ((variant "IpV4" (ConPos (TyCon "U32"))) (variant "IpV6" (ConPos (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")))) ())
(DImpl true "Eq" ((TyCon "IpAddr")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpV4" (PVar "$der$a0")) (PCon "IpV4" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "IpV6" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "IpAddr")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpV4" (PVar "$der$a0")) (PCon "IpV4" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "IpV4" (PVar "$der$a0")) (PCon "IpV6" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EVar "Lt")) (arm (PTuple (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "IpV4" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "IpV6" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a3")) (EVar "$der$b3"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Hashable" ((TyCon "IpAddr")) () ((im "hash" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IpV4" (PVar "$der$a0")) () (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 0))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (arm (PCon "IpV6" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 1))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (EApp (EVar "$core.hash") (EVar "$der$a1")))) (EApp (EVar "$core.hash") (EVar "$der$a2")))) (EApp (EVar "$core.hash") (EVar "$der$a3"))))))))
(DTypeSig true "v4" (TyFun (TyCon "U8") (TyFun (TyCon "U8") (TyFun (TyCon "U8") (TyFun (TyCon "U8") (TyCon "IpAddr"))))))
(DFunDef false "v4" ((PVar "a") (PVar "b") (PVar "c") (PVar "d")) (EApp (EVar "IpV4") (EApp (EVar "U32.truncate") (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EApp (EVar "U8.toInt") (EVar "a")) (ELit (LInt 256))) (EApp (EVar "U8.toInt") (EVar "b"))) (ELit (LInt 256))) (EApp (EVar "U8.toInt") (EVar "c"))) (ELit (LInt 256))) (EApp (EVar "U8.toInt") (EVar "d"))))))
(DTypeSig true "v6" (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyCon "IpAddr"))))))))))
(DFunDef false "v6" ((PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f") (PVar "g") (PVar "h")) (EApp (EApp (EApp (EApp (EVar "IpV6") (EApp (EApp (EVar "word") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "word") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "word") (EVar "e")) (EVar "f"))) (EApp (EApp (EVar "word") (EVar "g")) (EVar "h"))))
(DTypeSig false "word" (TyFun (TyCon "U16") (TyFun (TyCon "U16") (TyCon "U32"))))
(DFunDef false "word" ((PVar "hi") (PVar "lo")) (EApp (EVar "U32.truncate") (EBinOp "+" (EBinOp "*" (EApp (EVar "U16.toInt") (EVar "hi")) (ELit (LInt 65536))) (EApp (EVar "U16.toInt") (EVar "lo")))))
(DTypeSig true "fromBytes" (TyFun (TyCon "Bytes") (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "fromBytes" ((PVar "bs")) (EMatch (EApp (EApp (EMethodRef "map") (EVar "wordOf")) (EApp (EApp (EVar "chunks") (ELit (LInt 4))) (EApp (EMethodRef "toList") (EApp (EVar "B.toArray") (EVar "bs"))))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 4))))) (EApp (EVar "Some") (EApp (EVar "IpV4") (EVar "a")))) (arm (PList (PVar "a") (PVar "b") (PVar "c") (PVar "d")) ((GBool (EBinOp "==" (EApp (EVar "B.length") (EVar "bs")) (ELit (LInt 16))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "IpV6") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))) (arm PWild () (EVar "None"))))
(DTypeSig false "wordOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "U32")))
(DFunDef false "wordOf" ((PVar "octets")) (EApp (EVar "U32.truncate") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "o")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EVar "o")))) (ELit (LInt 0))) (EVar "octets"))))
(DTypeSig true "toBytes" (TyFun (TyCon "IpAddr") (TyCon "Bytes")))
(DFunDef false "toBytes" ((PCon "IpV4" (PVar "a"))) (EApp (EVar "U32.toBytesBE") (EVar "a")))
(DFunDef false "toBytes" ((PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EVar "B.concat") (EApp (EApp (EMethodRef "map") (EVar "U32.toBytesBE")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d")))))
(DTypeSig true "family" (TyFun (TyCon "IpAddr") (TyCon "Family")))
(DFunDef false "family" ((PCon "IpV4" PWild)) (EVar "V4"))
(DFunDef false "family" ((PCon "IpV6" PWild PWild PWild PWild)) (EVar "V6"))
(DTypeSig true "unmap" (TyFun (TyCon "IpAddr") (TyCon "IpAddr")))
(DFunDef false "unmap" ((PAs "ip" (PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EIf (EApp (EApp (EApp (EVar "isMappedPrefix") (EVar "a")) (EVar "b")) (EVar "c")) (EApp (EVar "IpV4") (EVar "d")) (EVar "ip")))
(DFunDef false "unmap" ((PVar "ip")) (EVar "ip"))
(DTypeSig false "isMappedPrefix" (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyCon "Bool")))))
(DFunDef false "isMappedPrefix" ((PVar "a") (PVar "b") (PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LInt 0)))) (EBinOp "==" (EVar "c") (ELit (LInt 65535)))))
(DTypeSig true "loopbackV4" (TyCon "IpAddr"))
(DFunDef false "loopbackV4" () (EApp (EVar "IpV4") (ELit (LInt 2130706433))))
(DTypeSig true "loopbackV6" (TyCon "IpAddr"))
(DFunDef false "loopbackV6" () (EApp (EApp (EApp (EApp (EVar "IpV6") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))
(DTypeSig true "unspecifiedV4" (TyCon "IpAddr"))
(DFunDef false "unspecifiedV4" () (EApp (EVar "IpV4") (ELit (LInt 0))))
(DTypeSig true "unspecifiedV6" (TyCon "IpAddr"))
(DFunDef false "unspecifiedV6" () (EApp (EApp (EApp (EApp (EVar "IpV6") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "parse" ((PVar "s")) (EIf (EBinOp "||" (EBinOp ">" (EApp (EVar "String.length") (EVar "s")) (ELit (LInt 45))) (EApp (EVar "not") (EApp (EApp (EVar "String.all") (EVar "isAddressChar")) (EVar "s")))) (EVar "None") (EIf (EApp (EApp (EVar "String.contains") (ELit (LString ":"))) (EVar "s")) (EApp (EVar "parseV6") (EVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "IpV4") (EApp (EVar "U32.truncate") (EVar "n"))))) (EApp (EVar "quadValue") (EVar "s"))))))
(DTypeSig false "isAddressChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAddressChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "hexDigit") (EVar "c")) (EVar "None")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar ":")))))
(DTypeSig false "quadValue" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "quadValue" ((PVar "s")) (EMatch (EApp (EApp (EMethodRef "map") (EVar "octet")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "s"))) (arm (PList (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b")) (PCon "Some" (PVar "c")) (PCon "Some" (PVar "d"))) () (EApp (EVar "Some") (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EVar "a") (ELit (LInt 256))) (EVar "b")) (ELit (LInt 256))) (EVar "c")) (ELit (LInt 256))) (EVar "d")))) (arm PWild () (EVar "None"))))
(DTypeSig false "octet" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "octet" ((PVar "t")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 255)))) (EBinOp "==" (EApp (EMethodRef "display") (EVar "n")) (EVar "t"))) (EApp (EVar "Some") (EVar "n")) (EVar "None")))) (EApp (EVar "Int.parse") (EVar "t"))))
(DTypeSig false "parseV6" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "parseV6" ((PVar "s")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "::"))) (EVar "s")) (arm (PCon "None") () (EApp (EApp (EDictApp "flatMap") (EVar "fromGroups")) (EApp (EApp (EVar "groupsOf") (EVar "True")) (EVar "s")))) (arm (PCon "Some" (PTuple (PVar "left") (PVar "right"))) () (EIf (EApp (EApp (EVar "String.contains") (ELit (LString "::"))) (EVar "right")) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "groupsOf") (EVar "False")) (EVar "left")) (EApp (EApp (EVar "groupsOf") (EVar "True")) (EVar "right"))) (arm (PTuple (PCon "Some" (PVar "l")) (PCon "Some" (PVar "r"))) ((GBool (EBinOp "<=" (EBinOp "+" (EApp (EMethodRef "length") (EVar "l")) (EApp (EMethodRef "length") (EVar "r"))) (ELit (LInt 7))))) (EApp (EVar "fromGroups") (EBinOp "++" (EBinOp "++" (EVar "l") (EApp (EApp (EVar "replicate") (EBinOp "-" (EBinOp "-" (ELit (LInt 8)) (EApp (EMethodRef "length") (EVar "l"))) (EApp (EMethodRef "length") (EVar "r")))) (ELit (LInt 0)))) (EVar "r")))) (arm PWild () (EVar "None")))))))
(DTypeSig false "groupsOf" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "groupsOf" (PWild (PLit (LString ""))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "groupsOf" ((PVar "tailOk") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PList (PVar "g"))) (EIf (EBinOp "&&" (EVar "tailOk") (EApp (EApp (EVar "String.contains") (ELit (LString "."))) (EVar "g"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EListLit (EBinOp "/" (EVar "v") (ELit (LInt 65536))) (EBinOp "%" (EVar "v") (ELit (LInt 65536)))))) (EApp (EVar "quadValue") (EVar "g"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EApp (EVar "hexGroup") (EVar "g"))))) (clause ((PCons (PVar "g") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexGroup") (EVar "g"))) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "xs")) (EApp (EVar "Some") (EBinOp "::" (EVar "x") (EVar "xs")))))))))) (EApp (EVar "go") (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "s")))))
(DTypeSig false "hexGroup" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexGroup" ((PVar "g")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "String.chars") (EVar "g"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EMethodRef "length") (EVar "cs")) (ELit (LInt 1))) (EBinOp ">" (EApp (EMethodRef "length") (EVar "cs")) (ELit (LInt 4)))) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "d")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "d")))) (ELit (LInt 0))) (EVar "ds")))) (EApp (EApp (EMethodRef "traverse") (EVar "hexDigit")) (EVar "cs")))))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexDigit" ((PVar "c")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "code") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 48))) (EBinOp "<=" (EVar "n") (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 97))) (EBinOp "<=" (EVar "n") (ELit (LInt 102)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65))) (EBinOp "<=" (EVar "n") (ELit (LInt 70)))) (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 55)))) (EVar "None")))))))
(DTypeSig false "fromGroups" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "IpAddr"))))
(DFunDef false "fromGroups" ((PList (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f") (PVar "g") (PVar "h"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "IpV6") (EApp (EApp (EVar "pair") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "pair") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "pair") (EVar "e")) (EVar "f"))) (EApp (EApp (EVar "pair") (EVar "g")) (EVar "h")))))
(DFunDef false "fromGroups" (PWild) (EVar "None"))
(DTypeSig false "pair" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "U32"))))
(DFunDef false "pair" ((PVar "hi") (PVar "lo")) (EApp (EVar "U32.truncate") (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 65536))) (EVar "lo"))))
(DTypeSig true "isUnspecified" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isUnspecified" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EBinOp "==" (EVar "a") (ELit (LInt 0)))) (arm (PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LInt 0)))) (EBinOp "==" (EVar "c") (ELit (LInt 0)))) (EBinOp "==" (EVar "d") (ELit (LInt 0)))))))
(DTypeSig true "isLoopback" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isLoopback" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 2130706432))) (ELit (LInt 8)))) (arm (PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (ELit (LInt 0))) (EBinOp "==" (EVar "b") (ELit (LInt 0)))) (EBinOp "==" (EVar "c") (ELit (LInt 0)))) (EBinOp "==" (EVar "d") (ELit (LInt 1)))))))
(DTypeSig true "isPrivate" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isPrivate" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 167772160))) (ELit (LInt 8))) (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 2886729728))) (ELit (LInt 12)))) (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 3232235520))) (ELit (LInt 16))))) (arm (PCon "IpV6" (PVar "a") PWild PWild PWild) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 4227858432))) (ELit (LInt 7))))))
(DTypeSig true "isLinkLocal" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isLinkLocal" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 2851995648))) (ELit (LInt 16)))) (arm (PCon "IpV6" (PVar "a") PWild PWild PWild) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 4269801472))) (ELit (LInt 10))))))
(DTypeSig true "isMulticast" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isMulticast" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 3758096384))) (ELit (LInt 4)))) (arm (PCon "IpV6" (PVar "a") PWild PWild PWild) () (EApp (EApp (EApp (EVar "inRange") (EVar "a")) (ELit (LInt 4278190080))) (ELit (LInt 8))))))
(DTypeSig true "isBroadcast" (TyFun (TyCon "IpAddr") (TyCon "Bool")))
(DFunDef false "isBroadcast" ((PVar "ip")) (EMatch (EApp (EVar "unmap") (EVar "ip")) (arm (PCon "IpV4" (PVar "a")) () (EBinOp "==" (EVar "a") (ELit (LInt 4294967295)))) (arm (PCon "IpV6" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "inRange" (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inRange" ((PVar "w") (PVar "start") (PVar "bits")) (EBinOp "==" (EApp (EApp (EVar "U32.shiftRight") (EVar "w")) (EBinOp "-" (ELit (LInt 32)) (EVar "bits"))) (EApp (EApp (EVar "U32.shiftRight") (EVar "start")) (EBinOp "-" (ELit (LInt 32)) (EVar "bits")))))
(DTypeSig false "render" (TyFun (TyCon "IpAddr") (TyCon "String")))
(DFunDef false "render" ((PCon "IpV4" (PVar "a"))) (EApp (EVar "renderV4") (EVar "a")))
(DFunDef false "render" ((PCon "IpV6" (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EIf (EApp (EApp (EApp (EVar "isMappedPrefix") (EVar "a")) (EVar "b")) (EVar "c")) (EBinOp "++" (ELit (LString "::ffff:")) (EApp (EVar "renderV4") (EVar "d"))) (EApp (EVar "renderGroups") (EApp (EApp (EDictApp "flatMap") (EVar "halves")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d"))))))
(DTypeSig false "renderV4" (TyFun (TyCon "U32") (TyCon "String")))
(DFunDef false "renderV4" ((PVar "w")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U32.toInt") (EVar "w"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "/" (EVar "n") (ELit (LInt 16777216))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "%" (EBinOp "/" (EVar "n") (ELit (LInt 65536))) (ELit (LInt 256))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "%" (EBinOp "/" (EVar "n") (ELit (LInt 256))) (ELit (LInt 256))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EBinOp "%" (EVar "n") (ELit (LInt 256))))) (ELit (LString ""))))))
(DTypeSig false "halves" (TyFun (TyCon "U32") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "halves" ((PVar "w")) (EListLit (EBinOp "/" (EApp (EVar "U32.toInt") (EVar "w")) (ELit (LInt 65536))) (EBinOp "%" (EApp (EVar "U32.toInt") (EVar "w")) (ELit (LInt 65536)))))
(DTypeSig false "renderGroups" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "renderGroups" ((PVar "gs")) (EMatch (EApp (EVar "longestZeroRun") (EVar "gs")) (arm (PCon "None") () (EApp (EVar "hexGroups") (EVar "gs"))) (arm (PCon "Some" (PTuple (PVar "start") (PVar "len"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hexGroups") (EApp (EApp (EVar "take") (EVar "start")) (EVar "gs"))))) (ELit (LString "::"))) (EApp (EVar "$core.display") (EApp (EVar "hexGroups") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "start") (EVar "len"))) (EVar "gs"))))) (ELit (LString ""))))))
(DTypeSig false "hexGroups" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "hexGroups" ((PVar "gs")) (EApp (EApp (EVar "join") (ELit (LString ":"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EApp (EApp (EVar "optionOr") (ELit (LString "0"))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 16))) (EVar "g"))))) (EVar "gs"))))
(DTypeSig false "longestZeroRun" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "longestZeroRun" ((PVar "gs")) (ELetGroup ((lgb "pick" (clause ((PVar "best") (PVar "i")) (EBlock (DoLet false false (PVar "len") (EApp (EMethodRef "length") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "gs"))))) (DoExpr (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "bestLen"))) ((GBool (EBinOp "<=" (EVar "len") (EVar "bestLen")))) (EVar "best")) (arm PWild () (EIf (EBinOp ">=" (EVar "len") (ELit (LInt 2))) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "len"))) (EVar "best"))))))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "pick")) (EVar "None")) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true))))
(DImpl true "Display" ((TyCon "IpAddr")) () ((im "display" ((PVar "ip")) (EApp (EVar "render") (EVar "ip")))))
(DImpl true "Debug" ((TyCon "IpAddr")) () ((im "debug" ((PVar "ip")) (EBinOp "++" (EBinOp "++" (ELit (LString "IpAddr ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "ip")))) (ELit (LString ""))))))
