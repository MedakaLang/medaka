# META
source_lines=348
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/net/ip_addr.mdk`.
--
-- The expected canonical texts come from RFC 5952 and from Python 3.13's
-- ipaddress module, not from this module. The hostile rows are the spellings
-- other parsers read in different ways (leading zeros, short and hex forms,
-- zone suffixes, malformed `::`); each must be refused.

import bytes as B
import list.{replicate, take}
import net.ip_addr.{
  Family(..), IpAddr, family, fromBytes, isBroadcast, isLinkLocal, isLoopback,
  isMulticast, isPrivate, isUnspecified, loopbackV4, loopbackV6, parse, toBytes,
  unmap, unspecifiedV4, unspecifiedV6, v4, v6
}
import string.{join, repeat}
import test.{
  Expectation, expectAll, expectEach, expectEqual, expectNone, expectNotEqual
}
import u8 as U8
import u16 as U16

-- # Building addresses for the tables and properties

-- The address in `s`, for rows whose text is known to be valid.
addr : String -> IpAddr
addr s = optionOrPanic "a test row's address parses: \{s}" (parse s)

-- The IPv4-mapped IPv6 form of an IPv4 address.
mapped : IpAddr -> IpAddr
mapped a =
  optionOrPanic
    "sixteen bytes make an address"
    (fromBytes
      (B.concat [
        B.fromU8Array [|0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255|],
        toBytes a,
      ]))

-- An IPv4 address from generated numbers.
v4From : List Int -> IpAddr
v4From ns = match take 4 (ns ++ replicate 4 0)
  [a, b, c, d] =>
    v4 (U8.truncate a) (U8.truncate b) (U8.truncate c) (U8.truncate d)
  _ => unspecifiedV4

-- An IPv6 address from generated numbers. A group is zero two times in
-- three, so every placement and length of a zero run occurs.
v6From : List Int -> IpAddr
v6From ns = match map biased (take 8 (ns ++ replicate 8 0))
  [a, b, c, d, e, f, g, h] => v6 a b c d e f g h
  _ => unspecifiedV6

biased : Int -> U16
biased n = if n % 3 /= 1 then 0 else U16.truncate (n * 7919)

-- An address of either family: IPv4 when `k` is even.
addrFrom : Int -> List Int -> IpAddr
addrFrom k ns = if isEven k then v4From ns else v6From ns

byteList : IpAddr -> List Int
byteList a = toList (B.toArray (toBytes a))

-- The eight groups written out in full, four hex digits each, no `::`.
expanded : IpAddr -> String
expanded a = join ":" (map groupHex (pairsOf (byteList a)))

groupHex : (Int, Int) -> String
groupHex (hi, lo) = U16.toHex (U16.truncate (hi * 256 + lo))

pairsOf : List Int -> List (Int, Int)
pairsOf (hi :: lo :: rest) = (hi, lo) :: pairsOf rest
pairsOf _ = []

-- # Parsing and rendering

-- Each text and its canonical rendering.
canonical : List (String, String)
canonical = [
  ("127.0.0.1", "127.0.0.1"),
  ("0.0.0.0", "0.0.0.0"),
  ("255.255.255.255", "255.255.255.255"),
  ("10.20.30.40", "10.20.30.40"),
  ("2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1"),
  ("2001:db8:0:1:1:1:1:1", "2001:db8:0:1:1:1:1:1"),
  ("1:0:0:2:0:0:0:3", "1:0:0:2::3"),
  ("2001:DB8::1", "2001:db8::1"),
  ("2001:0db8:0000:0000:0000:0000:0002:0001", "2001:db8::2:1"),
  ("2001:db8:0:0:0:0:0:1", "2001:db8::1"),
  ("::", "::"),
  ("::1", "::1"),
  ("1::", "1::"),
  ("1:2:3:4:5:6:7::", "1:2:3:4:5:6:7:0"),
  ("::2:3:4:5:6:7:8", "0:2:3:4:5:6:7:8"),
  ("fe80::1", "fe80::1"),
  ("::FFFF:192.168.0.1", "::ffff:192.168.0.1"),
  ("0:0:0:0:0:ffff:1.2.3.4", "::ffff:1.2.3.4"),
  ("::ffff:0:0", "::ffff:0.0.0.0"),
  ("1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:102:304"),
  ("::1.2.3.4", "::102:304"),
  (
    "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255",
    "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
  ),
]

test "valid texts render canonically" =
  expectEach
    (map
      (row =>
        (fst row, expectEqual (Some (snd row)) (map display (parse (fst row)))))
      canonical)

-- Texts that must be refused.
hostile : List String
hostile = [
  "010.0.0.1",
  "0x7f.0.0.1",
  "127.1",
  "2130706433",
  "1.2.3.4.",
  ".1.2.3.4",
  "1.2.3",
  "256.0.0.1",
  "1.2.3.-4",
  "+1.2.3.4",
  " 1.2.3.4",
  "1.2.3.4 ",
  "1.2.3.4\n",
  "1..2.3",
  "१.२.३.४",
  "１.２.３.４",
  "1.2.3.4%eth0",
  "",
  ".",
  ":",
  ":::",
  "1::2::3",
  "12345::",
  "1:2:3:4:5:6:7:8:9",
  "1:2:3:4:5:6:7",
  "1:2:3:4:5:6:7:8::",
  "1:2:3:4::5:6:7:8",
  ":1::",
  "1:",
  ":1",
  "fe80::1%eth0",
  "[::1]",
  "::ffff:1.2.3.04",
  "::ffff:1.2.3",
  "1.2.3.4::",
  "1.2.3.4:5::",
  "::1.2.3.4:5",
  "g::1",
  "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.2555",
  repeat 100000 "1",
  repeat 50000 "1:",
]

test "hostile texts are refused" =
  expectEach (map (s => (s, expectNone (parse s))) hostile)

test "the constants and constructors" = expectAll [
  expectEqual "127.0.0.1" (display loopbackV4),
  expectEqual "::1" (display loopbackV6),
  expectEqual "0.0.0.0" (display unspecifiedV4),
  expectEqual "::" (display unspecifiedV6),
  expectEqual (addr "192.168.0.1") (v4 192 168 0 1),
  expectEqual
    (addr "2001:db8::ff00:42:8329")
    (v6 0x2001 0xdb8 0 0 0 0xff00 0x42 0x8329),
  expectEqual "IpAddr 127.0.0.1" (debug loopbackV4),
  expectEqual "Some (IpAddr ::1)" (debug (parse "::1")),
]

test "family and unmap" = expectAll [
  expectEqual V4 (family loopbackV4),
  expectEqual V6 (family loopbackV6),
  expectEqual V6 (family (addr "::ffff:10.0.0.1")),
  expectEqual (addr "10.0.0.1") (unmap (addr "::ffff:10.0.0.1")),
  expectEqual (addr "::102:304") (unmap (addr "::102:304")),
  expectEqual (addr "::fffe:1.2.3.4") (unmap (addr "::fffe:1.2.3.4")),
  expectEqual (addr "1.2.3.4") (unmap (addr "1.2.3.4")),
  expectNotEqual (addr "10.0.0.1") (addr "::ffff:10.0.0.1"),
]

test "fromBytes reads four or sixteen bytes" = expectAll [
  expectEqual
    (Some (addr "1.2.3.4"))
    (fromBytes (B.fromU8Array [|1, 2, 3, 4|])),
  expectEqual
    (Some (addr "2001:db8::1"))
    (fromBytes
      (B.fromU8Array [|32, 1, 13, 184, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1|])),
  expectNone (fromBytes (B.fromU8Array [||])),
  expectNone (fromBytes (B.fromU8Array [|1, 2, 3|])),
  expectNone (fromBytes (B.fromU8Array [|1, 2, 3, 4, 5|])),
  expectNone
    (fromBytes (B.fromU8Array [|0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0|])),
  expectEqual [255, 255, 255, 255] (byteList (addr "255.255.255.255")),
]

test "every IPv4 address orders before every IPv6 address" = expectAll [
  expectEqual Lt (compare (addr "255.255.255.255") (addr "::")),
  expectEqual Lt (compare (addr "1.2.3.4") (addr "::ffff:1.2.3.4")),
  expectEqual Lt (compare (addr "9.255.255.255") (addr "10.0.0.0")),
  expectEqual Lt (compare (addr "::ffff") (addr "::1:0")),
  expectEqual
    Gt
    (compare (addr "ffff::") (addr "7fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")),
  expectEqual Gt (compare (addr "128.0.0.0") (addr "127.255.255.255")),
]

-- # Classification

-- A classifier's verdicts on the rows, each given as an IPv4 address or an
-- IPv6 one. An IPv4 row is checked as given and in its mapped form.
classify : String -> (IpAddr -> Bool) -> List (String, Bool) -> Expectation
classify name p rows =
  expectEach (flatMap (row => checkRow name p (fst row) (snd row)) rows)

checkRow : String ->
  (IpAddr -> Bool) ->
  String ->
  Bool ->
  List (String, Expectation)
checkRow name p s want =
  let a = addr s
  let plain = ("\{name} \{s}", expectEqual want (p a))
  if family a == V4 then
    [plain, ("\{name} ::ffff:\{s}", expectEqual want (p (mapped a)))]
  else
    [plain]

test "isUnspecified" = classify "isUnspecified" isUnspecified [
  ("0.0.0.0", True),
  ("0.0.0.1", False),
  ("::", True),
  ("::1", False),
  ("::ffff:0:1", False),
]

test "isLoopback covers 127.0.0.0/8 and ::1" = classify
  "isLoopback"
  isLoopback
  [
    ("126.255.255.255", False),
    ("127.0.0.0", True),
    ("127.0.0.1", True),
    ("127.255.255.255", True),
    ("128.0.0.0", False),
    ("::1", True),
    ("::", False),
    ("::2", False),
    ("1::1", False),
  ]

test "isPrivate covers RFC 1918 and fc00::/7" = classify "isPrivate" isPrivate [
  ("9.255.255.255", False),
  ("10.0.0.0", True),
  ("10.255.255.255", True),
  ("11.0.0.0", False),
  ("172.15.255.255", False),
  ("172.16.0.0", True),
  ("172.31.255.255", True),
  ("172.32.0.0", False),
  ("192.167.255.255", False),
  ("192.168.0.0", True),
  ("192.168.255.255", True),
  ("192.169.0.0", False),
  ("fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", False),
  ("fc00::", True),
  ("fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", True),
  ("fe00::", False),
]

test "isLinkLocal covers 169.254.0.0/16 and fe80::/10" = classify
  "isLinkLocal"
  isLinkLocal
  [
    ("169.253.255.255", False),
    ("169.254.0.0", True),
    ("169.254.255.255", True),
    ("169.255.0.0", False),
    ("fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff", False),
    ("fe80::", True),
    ("febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff", True),
    ("fec0::", False),
  ]

test "isMulticast covers 224.0.0.0/4 and ff00::/8" = classify
  "isMulticast"
  isMulticast
  [
    ("223.255.255.255", False),
    ("224.0.0.0", True),
    ("239.255.255.255", True),
    ("240.0.0.0", False),
    ("feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", False),
    ("ff00::", True),
    ("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", True),
  ]

test "isBroadcast is 255.255.255.255 only" = classify
  "isBroadcast"
  isBroadcast
  [
    ("255.255.255.254", False),
    ("255.255.255.255", True),
    ("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", False),
  ]

-- # Properties

prop "parse reads the rendering back" (k : Int) (ns : List Int) =
  let a = addrFrom k ns
  parse (display a) == Some a

prop "the rendering of a reparsed address is the same text" (k : Int) (ns : List Int) =
  let a = addrFrom k ns
  map display (parse (display a)) == Some (display a)

prop "the fully written-out form parses to the same address" (ns : List Int) =
  let a = v6From ns
  parse (expanded a) == Some a

prop "fromBytes reads toBytes back" (k : Int) (ns : List Int) =
  let a = addrFrom k ns
  fromBytes (toBytes a) == Some a

prop "the order is the family, then the bytes" (j : Int) (ms : List Int) (k : Int) (ns : List Int) =
  let a = addrFrom j ms
  let b = addrFrom k ns
  compare a b == compare (family a, byteList a) (family b, byteList b)

prop "addresses parsed from different texts hash equally when equal" (ns : List Int) =
  let a = v6From ns
  map hash (parse (expanded a)) == Some (hash a)

prop "a classifier answers for a mapped address as for the IPv4 inside" (ns : List Int) =
  let a = v4From ns
  let m = mapped a
  unmap m == a
    && isUnspecified m == isUnspecified a
    && isLoopback m == isLoopback a
    && isPrivate m == isPrivate a
    && isLinkLocal m == isLinkLocal a
    && isMulticast m == isMulticast a
    && isBroadcast m == isBroadcast a
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false))))
(DUse false (UseGroup ("net" "ip_addr") ((mem "Family" true) (mem "IpAddr" false) (mem "family" false) (mem "fromBytes" false) (mem "isBroadcast" false) (mem "isLinkLocal" false) (mem "isLoopback" false) (mem "isMulticast" false) (mem "isPrivate" false) (mem "isUnspecified" false) (mem "loopbackV4" false) (mem "loopbackV6" false) (mem "parse" false) (mem "toBytes" false) (mem "unmap" false) (mem "unspecifiedV4" false) (mem "unspecifiedV6" false) (mem "v4" false) (mem "v6" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DTypeSig false "addr" (TyFun (TyCon "String") (TyCon "IpAddr")))
(DFunDef false "addr" ((PVar "s")) (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's address parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "parse") (EVar "s"))))
(DTypeSig false "mapped" (TyFun (TyCon "IpAddr") (TyCon "IpAddr")))
(DFunDef false "mapped" ((PVar "a")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "sixteen bytes make an address"))) (EApp (EVar "fromBytes") (EApp (EVar "B.concat") (EListLit (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 255)))) (EApp (EVar "toBytes") (EVar "a")))))))
(DTypeSig false "v4From" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "IpAddr")))
(DFunDef false "v4From" ((PVar "ns")) (EMatch (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "++" (EVar "ns") (EApp (EApp (EVar "replicate") (ELit (LInt 4))) (ELit (LInt 0))))) (arm (PList (PVar "a") (PVar "b") (PVar "c") (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "v4") (EApp (EVar "U8.truncate") (EVar "a"))) (EApp (EVar "U8.truncate") (EVar "b"))) (EApp (EVar "U8.truncate") (EVar "c"))) (EApp (EVar "U8.truncate") (EVar "d")))) (arm PWild () (EVar "unspecifiedV4"))))
(DTypeSig false "v6From" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "IpAddr")))
(DFunDef false "v6From" ((PVar "ns")) (EMatch (EApp (EApp (EVar "map") (EVar "biased")) (EApp (EApp (EVar "take") (ELit (LInt 8))) (EBinOp "++" (EVar "ns") (EApp (EApp (EVar "replicate") (ELit (LInt 8))) (ELit (LInt 0)))))) (arm (PList (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f") (PVar "g") (PVar "h")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "v6") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")) (EVar "e")) (EVar "f")) (EVar "g")) (EVar "h"))) (arm PWild () (EVar "unspecifiedV6"))))
(DTypeSig false "biased" (TyFun (TyCon "Int") (TyCon "U16")))
(DFunDef false "biased" ((PVar "n")) (EIf (EBinOp "/=" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0)) (EApp (EVar "U16.truncate") (EBinOp "*" (EVar "n") (ELit (LInt 7919))))))
(DTypeSig false "addrFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "IpAddr"))))
(DFunDef false "addrFrom" ((PVar "k") (PVar "ns")) (EIf (EApp (EVar "isEven") (EVar "k")) (EApp (EVar "v4From") (EVar "ns")) (EApp (EVar "v6From") (EVar "ns"))))
(DTypeSig false "byteList" (TyFun (TyCon "IpAddr") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "byteList" ((PVar "a")) (EApp (EVar "toList") (EApp (EVar "B.toArray") (EApp (EVar "toBytes") (EVar "a")))))
(DTypeSig false "expanded" (TyFun (TyCon "IpAddr") (TyCon "String")))
(DFunDef false "expanded" ((PVar "a")) (EApp (EApp (EVar "join") (ELit (LString ":"))) (EApp (EApp (EVar "map") (EVar "groupHex")) (EApp (EVar "pairsOf") (EApp (EVar "byteList") (EVar "a"))))))
(DTypeSig false "groupHex" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "String")))
(DFunDef false "groupHex" ((PTuple (PVar "hi") (PVar "lo"))) (EApp (EVar "U16.toHex") (EApp (EVar "U16.truncate") (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 256))) (EVar "lo")))))
(DTypeSig false "pairsOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "pairsOf" ((PCons (PVar "hi") (PCons (PVar "lo") (PVar "rest")))) (EBinOp "::" (ETuple (EVar "hi") (EVar "lo")) (EApp (EVar "pairsOf") (EVar "rest"))))
(DFunDef false "pairsOf" (PWild) (EListLit))
(DTypeSig false "canonical" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "canonical" () (EListLit (ETuple (ELit (LString "127.0.0.1")) (ELit (LString "127.0.0.1"))) (ETuple (ELit (LString "0.0.0.0")) (ELit (LString "0.0.0.0"))) (ETuple (ELit (LString "255.255.255.255")) (ELit (LString "255.255.255.255"))) (ETuple (ELit (LString "10.20.30.40")) (ELit (LString "10.20.30.40"))) (ETuple (ELit (LString "2001:db8:0:0:1:0:0:1")) (ELit (LString "2001:db8::1:0:0:1"))) (ETuple (ELit (LString "2001:db8:0:1:1:1:1:1")) (ELit (LString "2001:db8:0:1:1:1:1:1"))) (ETuple (ELit (LString "1:0:0:2:0:0:0:3")) (ELit (LString "1:0:0:2::3"))) (ETuple (ELit (LString "2001:DB8::1")) (ELit (LString "2001:db8::1"))) (ETuple (ELit (LString "2001:0db8:0000:0000:0000:0000:0002:0001")) (ELit (LString "2001:db8::2:1"))) (ETuple (ELit (LString "2001:db8:0:0:0:0:0:1")) (ELit (LString "2001:db8::1"))) (ETuple (ELit (LString "::")) (ELit (LString "::"))) (ETuple (ELit (LString "::1")) (ELit (LString "::1"))) (ETuple (ELit (LString "1::")) (ELit (LString "1::"))) (ETuple (ELit (LString "1:2:3:4:5:6:7::")) (ELit (LString "1:2:3:4:5:6:7:0"))) (ETuple (ELit (LString "::2:3:4:5:6:7:8")) (ELit (LString "0:2:3:4:5:6:7:8"))) (ETuple (ELit (LString "fe80::1")) (ELit (LString "fe80::1"))) (ETuple (ELit (LString "::FFFF:192.168.0.1")) (ELit (LString "::ffff:192.168.0.1"))) (ETuple (ELit (LString "0:0:0:0:0:ffff:1.2.3.4")) (ELit (LString "::ffff:1.2.3.4"))) (ETuple (ELit (LString "::ffff:0:0")) (ELit (LString "::ffff:0.0.0.0"))) (ETuple (ELit (LString "1:2:3:4:5:6:1.2.3.4")) (ELit (LString "1:2:3:4:5:6:102:304"))) (ETuple (ELit (LString "::1.2.3.4")) (ELit (LString "::102:304"))) (ETuple (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255")) (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")))))
(DTest false "valid texts render canonically" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "parse") (EApp (EVar "fst") (EVar "row")))))))) (EVar "canonical"))))
(DTypeSig false "hostile" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostile" () (EListLit (ELit (LString "010.0.0.1")) (ELit (LString "0x7f.0.0.1")) (ELit (LString "127.1")) (ELit (LString "2130706433")) (ELit (LString "1.2.3.4.")) (ELit (LString ".1.2.3.4")) (ELit (LString "1.2.3")) (ELit (LString "256.0.0.1")) (ELit (LString "1.2.3.-4")) (ELit (LString "+1.2.3.4")) (ELit (LString " 1.2.3.4")) (ELit (LString "1.2.3.4 ")) (ELit (LString "1.2.3.4\n")) (ELit (LString "1..2.3")) (ELit (LString "१.२.३.४")) (ELit (LString "１.２.３.４")) (ELit (LString "1.2.3.4%eth0")) (ELit (LString "")) (ELit (LString ".")) (ELit (LString ":")) (ELit (LString ":::")) (ELit (LString "1::2::3")) (ELit (LString "12345::")) (ELit (LString "1:2:3:4:5:6:7:8:9")) (ELit (LString "1:2:3:4:5:6:7")) (ELit (LString "1:2:3:4:5:6:7:8::")) (ELit (LString "1:2:3:4::5:6:7:8")) (ELit (LString ":1::")) (ELit (LString "1:")) (ELit (LString ":1")) (ELit (LString "fe80::1%eth0")) (ELit (LString "[::1]")) (ELit (LString "::ffff:1.2.3.04")) (ELit (LString "::ffff:1.2.3")) (ELit (LString "1.2.3.4::")) (ELit (LString "1.2.3.4:5::")) (ELit (LString "::1.2.3.4:5")) (ELit (LString "g::1")) (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.2555")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "1"))) (EApp (EApp (EVar "repeat") (ELit (LInt 50000))) (ELit (LString "1:")))))
(DTest false "hostile texts are refused" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "expectNone") (EApp (EVar "parse") (EVar "s")))))) (EVar "hostile"))))
(DTest false "the constants and constructors" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "127.0.0.1"))) (EApp (EVar "display") (EVar "loopbackV4"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "::1"))) (EApp (EVar "display") (EVar "loopbackV6"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.0.0.0"))) (EApp (EVar "display") (EVar "unspecifiedV4"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "::"))) (EApp (EVar "display") (EVar "unspecifiedV6"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "192.168.0.1")))) (EApp (EApp (EApp (EApp (EVar "v4") (ELit (LInt 192))) (ELit (LInt 168))) (ELit (LInt 0))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "2001:db8::ff00:42:8329")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "v6") (ELit (LInt 8193))) (ELit (LInt 3512))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 65280))) (ELit (LInt 66))) (ELit (LInt 33577)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "IpAddr 127.0.0.1"))) (EApp (EVar "debug") (EVar "loopbackV4"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (IpAddr ::1)"))) (EApp (EVar "debug") (EApp (EVar "parse") (ELit (LString "::1"))))))))
(DTest false "family and unmap" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "V4")) (EApp (EVar "family") (EVar "loopbackV4"))) (EApp (EApp (EVar "expectEqual") (EVar "V6")) (EApp (EVar "family") (EVar "loopbackV6"))) (EApp (EApp (EVar "expectEqual") (EVar "V6")) (EApp (EVar "family") (EApp (EVar "addr") (ELit (LString "::ffff:10.0.0.1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "10.0.0.1")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "::ffff:10.0.0.1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "::102:304")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "::102:304"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "::fffe:1.2.3.4")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "::fffe:1.2.3.4"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "1.2.3.4")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "1.2.3.4"))))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "addr") (ELit (LString "10.0.0.1")))) (EApp (EVar "addr") (ELit (LString "::ffff:10.0.0.1")))))))
(DTest false "fromBytes reads four or sixteen bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "addr") (ELit (LString "1.2.3.4"))))) (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "addr") (ELit (LString "2001:db8::1"))))) (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 32)) (ELit (LInt 1)) (ELit (LInt 13)) (ELit (LInt 184)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 1)))))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit)))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)))) (EApp (EVar "byteList") (EApp (EVar "addr") (ELit (LString "255.255.255.255"))))))))
(DTest false "every IPv4 address orders before every IPv6 address" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EVar "addr") (ELit (LString "255.255.255.255")))) (EApp (EVar "addr") (ELit (LString "::"))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EVar "addr") (ELit (LString "1.2.3.4")))) (EApp (EVar "addr") (ELit (LString "::ffff:1.2.3.4"))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EVar "addr") (ELit (LString "9.255.255.255")))) (EApp (EVar "addr") (ELit (LString "10.0.0.0"))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EVar "addr") (ELit (LString "::ffff")))) (EApp (EVar "addr") (ELit (LString "::1:0"))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EVar "compare") (EApp (EVar "addr") (ELit (LString "ffff::")))) (EApp (EVar "addr") (ELit (LString "7fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EVar "compare") (EApp (EVar "addr") (ELit (LString "128.0.0.0")))) (EApp (EVar "addr") (ELit (LString "127.255.255.255"))))))))
(DTypeSig false "classify" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "IpAddr") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyCon "Expectation")))))
(DFunDef false "classify" ((PVar "name") (PVar "p") (PVar "rows")) (EApp (EVar "expectEach") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EApp (EApp (EApp (EApp (EVar "checkRow") (EVar "name")) (EVar "p")) (EApp (EVar "fst") (EVar "row"))) (EApp (EVar "snd") (EVar "row"))))) (EVar "rows"))))
(DTypeSig false "checkRow" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "IpAddr") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expectation"))))))))
(DFunDef false "checkRow" ((PVar "name") (PVar "p") (PVar "s") (PVar "want")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "addr") (EVar "s"))) (DoLet false false (PVar "plain") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EVar "want")) (EApp (EVar "p") (EVar "a"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "family") (EVar "a")) (EVar "V4")) (EListLit (EVar "plain") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ::ffff:"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EVar "want")) (EApp (EVar "p") (EApp (EVar "mapped") (EVar "a")))))) (EListLit (EVar "plain"))))))
(DTest false "isUnspecified" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isUnspecified"))) (EVar "isUnspecified")) (EListLit (ETuple (ELit (LString "0.0.0.0")) (EVar "True")) (ETuple (ELit (LString "0.0.0.1")) (EVar "False")) (ETuple (ELit (LString "::")) (EVar "True")) (ETuple (ELit (LString "::1")) (EVar "False")) (ETuple (ELit (LString "::ffff:0:1")) (EVar "False")))))
(DTest false "isLoopback covers 127.0.0.0/8 and ::1" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isLoopback"))) (EVar "isLoopback")) (EListLit (ETuple (ELit (LString "126.255.255.255")) (EVar "False")) (ETuple (ELit (LString "127.0.0.0")) (EVar "True")) (ETuple (ELit (LString "127.0.0.1")) (EVar "True")) (ETuple (ELit (LString "127.255.255.255")) (EVar "True")) (ETuple (ELit (LString "128.0.0.0")) (EVar "False")) (ETuple (ELit (LString "::1")) (EVar "True")) (ETuple (ELit (LString "::")) (EVar "False")) (ETuple (ELit (LString "::2")) (EVar "False")) (ETuple (ELit (LString "1::1")) (EVar "False")))))
(DTest false "isPrivate covers RFC 1918 and fc00::/7" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isPrivate"))) (EVar "isPrivate")) (EListLit (ETuple (ELit (LString "9.255.255.255")) (EVar "False")) (ETuple (ELit (LString "10.0.0.0")) (EVar "True")) (ETuple (ELit (LString "10.255.255.255")) (EVar "True")) (ETuple (ELit (LString "11.0.0.0")) (EVar "False")) (ETuple (ELit (LString "172.15.255.255")) (EVar "False")) (ETuple (ELit (LString "172.16.0.0")) (EVar "True")) (ETuple (ELit (LString "172.31.255.255")) (EVar "True")) (ETuple (ELit (LString "172.32.0.0")) (EVar "False")) (ETuple (ELit (LString "192.167.255.255")) (EVar "False")) (ETuple (ELit (LString "192.168.0.0")) (EVar "True")) (ETuple (ELit (LString "192.168.255.255")) (EVar "True")) (ETuple (ELit (LString "192.169.0.0")) (EVar "False")) (ETuple (ELit (LString "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "fc00::")) (EVar "True")) (ETuple (ELit (LString "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")) (ETuple (ELit (LString "fe00::")) (EVar "False")))))
(DTest false "isLinkLocal covers 169.254.0.0/16 and fe80::/10" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isLinkLocal"))) (EVar "isLinkLocal")) (EListLit (ETuple (ELit (LString "169.253.255.255")) (EVar "False")) (ETuple (ELit (LString "169.254.0.0")) (EVar "True")) (ETuple (ELit (LString "169.254.255.255")) (EVar "True")) (ETuple (ELit (LString "169.255.0.0")) (EVar "False")) (ETuple (ELit (LString "fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "fe80::")) (EVar "True")) (ETuple (ELit (LString "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")) (ETuple (ELit (LString "fec0::")) (EVar "False")))))
(DTest false "isMulticast covers 224.0.0.0/4 and ff00::/8" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isMulticast"))) (EVar "isMulticast")) (EListLit (ETuple (ELit (LString "223.255.255.255")) (EVar "False")) (ETuple (ELit (LString "224.0.0.0")) (EVar "True")) (ETuple (ELit (LString "239.255.255.255")) (EVar "True")) (ETuple (ELit (LString "240.0.0.0")) (EVar "False")) (ETuple (ELit (LString "feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "ff00::")) (EVar "True")) (ETuple (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")))))
(DTest false "isBroadcast is 255.255.255.255 only" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isBroadcast"))) (EVar "isBroadcast")) (EListLit (ETuple (ELit (LString "255.255.255.254")) (EVar "False")) (ETuple (ELit (LString "255.255.255.255")) (EVar "True")) (ETuple (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")))))
(DProp false "parse reads the rendering back" ((pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "display") (EVar "a"))) (EApp (EVar "Some") (EVar "a"))))))
(DProp false "the rendering of a reparsed address is the same text" ((pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "parse") (EApp (EVar "display") (EVar "a")))) (EApp (EVar "Some") (EApp (EVar "display") (EVar "a")))))))
(DProp false "the fully written-out form parses to the same address" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "v6From") (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "expanded") (EVar "a"))) (EApp (EVar "Some") (EVar "a"))))))
(DProp false "fromBytes reads toBytes back" ((pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "fromBytes") (EApp (EVar "toBytes") (EVar "a"))) (EApp (EVar "Some") (EVar "a"))))))
(DProp false "the order is the family, then the bytes" ((pp "j" (TyCon "Int")) (pp "ms" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "j")) (EVar "ms"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "compare") (ETuple (EApp (EVar "family") (EVar "a")) (EApp (EVar "byteList") (EVar "a")))) (ETuple (EApp (EVar "family") (EVar "b")) (EApp (EVar "byteList") (EVar "b"))))))))
(DProp false "addresses parsed from different texts hash equally when equal" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "v6From") (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "hash")) (EApp (EVar "parse") (EApp (EVar "expanded") (EVar "a")))) (EApp (EVar "Some") (EApp (EVar "hash") (EVar "a")))))))
(DProp false "a classifier answers for a mapped address as for the IPv4 inside" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "v4From") (EVar "ns"))) (DoLet false false (PVar "m") (EApp (EVar "mapped") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "unmap") (EVar "m")) (EVar "a")) (EBinOp "==" (EApp (EVar "isUnspecified") (EVar "m")) (EApp (EVar "isUnspecified") (EVar "a")))) (EBinOp "==" (EApp (EVar "isLoopback") (EVar "m")) (EApp (EVar "isLoopback") (EVar "a")))) (EBinOp "==" (EApp (EVar "isPrivate") (EVar "m")) (EApp (EVar "isPrivate") (EVar "a")))) (EBinOp "==" (EApp (EVar "isLinkLocal") (EVar "m")) (EApp (EVar "isLinkLocal") (EVar "a")))) (EBinOp "==" (EApp (EVar "isMulticast") (EVar "m")) (EApp (EVar "isMulticast") (EVar "a")))) (EBinOp "==" (EApp (EVar "isBroadcast") (EVar "m")) (EApp (EVar "isBroadcast") (EVar "a")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false))))
(DUse false (UseGroup ("net" "ip_addr") ((mem "Family" true) (mem "IpAddr" false) (mem "family" false) (mem "fromBytes" false) (mem "isBroadcast" false) (mem "isLinkLocal" false) (mem "isLoopback" false) (mem "isMulticast" false) (mem "isPrivate" false) (mem "isUnspecified" false) (mem "loopbackV4" false) (mem "loopbackV6" false) (mem "parse" false) (mem "toBytes" false) (mem "unmap" false) (mem "unspecifiedV4" false) (mem "unspecifiedV6" false) (mem "v4" false) (mem "v6" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DTypeSig false "addr" (TyFun (TyCon "String") (TyCon "IpAddr")))
(DFunDef false "addr" ((PVar "s")) (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's address parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "parse") (EVar "s"))))
(DTypeSig false "mapped" (TyFun (TyCon "IpAddr") (TyCon "IpAddr")))
(DFunDef false "mapped" ((PVar "a")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "sixteen bytes make an address"))) (EApp (EVar "fromBytes") (EApp (EVar "B.concat") (EListLit (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 255)))) (EApp (EVar "toBytes") (EVar "a")))))))
(DTypeSig false "v4From" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "IpAddr")))
(DFunDef false "v4From" ((PVar "ns")) (EMatch (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "++" (EVar "ns") (EApp (EApp (EVar "replicate") (ELit (LInt 4))) (ELit (LInt 0))))) (arm (PList (PVar "a") (PVar "b") (PVar "c") (PVar "d")) () (EApp (EApp (EApp (EApp (EVar "v4") (EApp (EVar "U8.truncate") (EVar "a"))) (EApp (EVar "U8.truncate") (EVar "b"))) (EApp (EVar "U8.truncate") (EVar "c"))) (EApp (EVar "U8.truncate") (EVar "d")))) (arm PWild () (EVar "unspecifiedV4"))))
(DTypeSig false "v6From" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "IpAddr")))
(DFunDef false "v6From" ((PVar "ns")) (EMatch (EApp (EApp (EMethodRef "map") (EVar "biased")) (EApp (EApp (EVar "take") (ELit (LInt 8))) (EBinOp "++" (EVar "ns") (EApp (EApp (EVar "replicate") (ELit (LInt 8))) (ELit (LInt 0)))))) (arm (PList (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f") (PVar "g") (PVar "h")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "v6") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")) (EVar "e")) (EVar "f")) (EVar "g")) (EVar "h"))) (arm PWild () (EVar "unspecifiedV6"))))
(DTypeSig false "biased" (TyFun (TyCon "Int") (TyCon "U16")))
(DFunDef false "biased" ((PVar "n")) (EIf (EBinOp "/=" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0)) (EApp (EVar "U16.truncate") (EBinOp "*" (EVar "n") (ELit (LInt 7919))))))
(DTypeSig false "addrFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "IpAddr"))))
(DFunDef false "addrFrom" ((PVar "k") (PVar "ns")) (EIf (EApp (EVar "isEven") (EVar "k")) (EApp (EVar "v4From") (EVar "ns")) (EApp (EVar "v6From") (EVar "ns"))))
(DTypeSig false "byteList" (TyFun (TyCon "IpAddr") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "byteList" ((PVar "a")) (EApp (EMethodRef "toList") (EApp (EVar "B.toArray") (EApp (EVar "toBytes") (EVar "a")))))
(DTypeSig false "expanded" (TyFun (TyCon "IpAddr") (TyCon "String")))
(DFunDef false "expanded" ((PVar "a")) (EApp (EApp (EVar "join") (ELit (LString ":"))) (EApp (EApp (EMethodRef "map") (EVar "groupHex")) (EApp (EVar "pairsOf") (EApp (EVar "byteList") (EVar "a"))))))
(DTypeSig false "groupHex" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "String")))
(DFunDef false "groupHex" ((PTuple (PVar "hi") (PVar "lo"))) (EApp (EVar "U16.toHex") (EApp (EVar "U16.truncate") (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 256))) (EVar "lo")))))
(DTypeSig false "pairsOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "pairsOf" ((PCons (PVar "hi") (PCons (PVar "lo") (PVar "rest")))) (EBinOp "::" (ETuple (EVar "hi") (EVar "lo")) (EApp (EVar "pairsOf") (EVar "rest"))))
(DFunDef false "pairsOf" (PWild) (EListLit))
(DTypeSig false "canonical" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "canonical" () (EListLit (ETuple (ELit (LString "127.0.0.1")) (ELit (LString "127.0.0.1"))) (ETuple (ELit (LString "0.0.0.0")) (ELit (LString "0.0.0.0"))) (ETuple (ELit (LString "255.255.255.255")) (ELit (LString "255.255.255.255"))) (ETuple (ELit (LString "10.20.30.40")) (ELit (LString "10.20.30.40"))) (ETuple (ELit (LString "2001:db8:0:0:1:0:0:1")) (ELit (LString "2001:db8::1:0:0:1"))) (ETuple (ELit (LString "2001:db8:0:1:1:1:1:1")) (ELit (LString "2001:db8:0:1:1:1:1:1"))) (ETuple (ELit (LString "1:0:0:2:0:0:0:3")) (ELit (LString "1:0:0:2::3"))) (ETuple (ELit (LString "2001:DB8::1")) (ELit (LString "2001:db8::1"))) (ETuple (ELit (LString "2001:0db8:0000:0000:0000:0000:0002:0001")) (ELit (LString "2001:db8::2:1"))) (ETuple (ELit (LString "2001:db8:0:0:0:0:0:1")) (ELit (LString "2001:db8::1"))) (ETuple (ELit (LString "::")) (ELit (LString "::"))) (ETuple (ELit (LString "::1")) (ELit (LString "::1"))) (ETuple (ELit (LString "1::")) (ELit (LString "1::"))) (ETuple (ELit (LString "1:2:3:4:5:6:7::")) (ELit (LString "1:2:3:4:5:6:7:0"))) (ETuple (ELit (LString "::2:3:4:5:6:7:8")) (ELit (LString "0:2:3:4:5:6:7:8"))) (ETuple (ELit (LString "fe80::1")) (ELit (LString "fe80::1"))) (ETuple (ELit (LString "::FFFF:192.168.0.1")) (ELit (LString "::ffff:192.168.0.1"))) (ETuple (ELit (LString "0:0:0:0:0:ffff:1.2.3.4")) (ELit (LString "::ffff:1.2.3.4"))) (ETuple (ELit (LString "::ffff:0:0")) (ELit (LString "::ffff:0.0.0.0"))) (ETuple (ELit (LString "1:2:3:4:5:6:1.2.3.4")) (ELit (LString "1:2:3:4:5:6:102:304"))) (ETuple (ELit (LString "::1.2.3.4")) (ELit (LString "::102:304"))) (ETuple (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255")) (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")))))
(DTest false "valid texts render canonically" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "parse") (EApp (EVar "fst") (EVar "row")))))))) (EVar "canonical"))))
(DTypeSig false "hostile" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostile" () (EListLit (ELit (LString "010.0.0.1")) (ELit (LString "0x7f.0.0.1")) (ELit (LString "127.1")) (ELit (LString "2130706433")) (ELit (LString "1.2.3.4.")) (ELit (LString ".1.2.3.4")) (ELit (LString "1.2.3")) (ELit (LString "256.0.0.1")) (ELit (LString "1.2.3.-4")) (ELit (LString "+1.2.3.4")) (ELit (LString " 1.2.3.4")) (ELit (LString "1.2.3.4 ")) (ELit (LString "1.2.3.4\n")) (ELit (LString "1..2.3")) (ELit (LString "१.२.३.४")) (ELit (LString "１.２.３.４")) (ELit (LString "1.2.3.4%eth0")) (ELit (LString "")) (ELit (LString ".")) (ELit (LString ":")) (ELit (LString ":::")) (ELit (LString "1::2::3")) (ELit (LString "12345::")) (ELit (LString "1:2:3:4:5:6:7:8:9")) (ELit (LString "1:2:3:4:5:6:7")) (ELit (LString "1:2:3:4:5:6:7:8::")) (ELit (LString "1:2:3:4::5:6:7:8")) (ELit (LString ":1::")) (ELit (LString "1:")) (ELit (LString ":1")) (ELit (LString "fe80::1%eth0")) (ELit (LString "[::1]")) (ELit (LString "::ffff:1.2.3.04")) (ELit (LString "::ffff:1.2.3")) (ELit (LString "1.2.3.4::")) (ELit (LString "1.2.3.4:5::")) (ELit (LString "::1.2.3.4:5")) (ELit (LString "g::1")) (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.2555")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "1"))) (EApp (EApp (EVar "repeat") (ELit (LInt 50000))) (ELit (LString "1:")))))
(DTest false "hostile texts are refused" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "expectNone") (EApp (EVar "parse") (EVar "s")))))) (EVar "hostile"))))
(DTest false "the constants and constructors" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "127.0.0.1"))) (EApp (EMethodRef "display") (EVar "loopbackV4"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "::1"))) (EApp (EMethodRef "display") (EVar "loopbackV6"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.0.0.0"))) (EApp (EMethodRef "display") (EVar "unspecifiedV4"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "::"))) (EApp (EMethodRef "display") (EVar "unspecifiedV6"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "192.168.0.1")))) (EApp (EApp (EApp (EApp (EVar "v4") (ELit (LInt 192))) (ELit (LInt 168))) (ELit (LInt 0))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "2001:db8::ff00:42:8329")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "v6") (ELit (LInt 8193))) (ELit (LInt 3512))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 65280))) (ELit (LInt 66))) (ELit (LInt 33577)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "IpAddr 127.0.0.1"))) (EApp (EMethodRef "debug") (EVar "loopbackV4"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (IpAddr ::1)"))) (EApp (EMethodRef "debug") (EApp (EVar "parse") (ELit (LString "::1"))))))))
(DTest false "family and unmap" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "V4")) (EApp (EVar "family") (EVar "loopbackV4"))) (EApp (EApp (EVar "expectEqual") (EVar "V6")) (EApp (EVar "family") (EVar "loopbackV6"))) (EApp (EApp (EVar "expectEqual") (EVar "V6")) (EApp (EVar "family") (EApp (EVar "addr") (ELit (LString "::ffff:10.0.0.1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "10.0.0.1")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "::ffff:10.0.0.1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "::102:304")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "::102:304"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "::fffe:1.2.3.4")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "::fffe:1.2.3.4"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "addr") (ELit (LString "1.2.3.4")))) (EApp (EVar "unmap") (EApp (EVar "addr") (ELit (LString "1.2.3.4"))))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "addr") (ELit (LString "10.0.0.1")))) (EApp (EVar "addr") (ELit (LString "::ffff:10.0.0.1")))))))
(DTest false "fromBytes reads four or sixteen bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "addr") (ELit (LString "1.2.3.4"))))) (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "addr") (ELit (LString "2001:db8::1"))))) (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 32)) (ELit (LInt 1)) (ELit (LInt 13)) (ELit (LInt 184)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 1)))))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit)))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EVar "expectNone") (EApp (EVar "fromBytes") (EApp (EVar "B.fromU8Array") (EArrayLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)) (ELit (LInt 255)))) (EApp (EVar "byteList") (EApp (EVar "addr") (ELit (LString "255.255.255.255"))))))))
(DTest false "every IPv4 address orders before every IPv6 address" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "addr") (ELit (LString "255.255.255.255")))) (EApp (EVar "addr") (ELit (LString "::"))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "addr") (ELit (LString "1.2.3.4")))) (EApp (EVar "addr") (ELit (LString "::ffff:1.2.3.4"))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "addr") (ELit (LString "9.255.255.255")))) (EApp (EVar "addr") (ELit (LString "10.0.0.0"))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "addr") (ELit (LString "::ffff")))) (EApp (EVar "addr") (ELit (LString "::1:0"))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "addr") (ELit (LString "ffff::")))) (EApp (EVar "addr") (ELit (LString "7fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "addr") (ELit (LString "128.0.0.0")))) (EApp (EVar "addr") (ELit (LString "127.255.255.255"))))))))
(DTypeSig false "classify" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "IpAddr") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyCon "Expectation")))))
(DFunDef false "classify" ((PVar "name") (PVar "p") (PVar "rows")) (EApp (EVar "expectEach") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EApp (EApp (EApp (EApp (EVar "checkRow") (EVar "name")) (EVar "p")) (EApp (EVar "fst") (EVar "row"))) (EApp (EVar "snd") (EVar "row"))))) (EVar "rows"))))
(DTypeSig false "checkRow" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "IpAddr") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expectation"))))))))
(DFunDef false "checkRow" ((PVar "name") (PVar "p") (PVar "s") (PVar "want")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "addr") (EVar "s"))) (DoLet false false (PVar "plain") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EVar "want")) (EApp (EVar "p") (EVar "a"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "family") (EVar "a")) (EVar "V4")) (EListLit (EVar "plain") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ::ffff:"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EVar "want")) (EApp (EVar "p") (EApp (EVar "mapped") (EVar "a")))))) (EListLit (EVar "plain"))))))
(DTest false "isUnspecified" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isUnspecified"))) (EVar "isUnspecified")) (EListLit (ETuple (ELit (LString "0.0.0.0")) (EVar "True")) (ETuple (ELit (LString "0.0.0.1")) (EVar "False")) (ETuple (ELit (LString "::")) (EVar "True")) (ETuple (ELit (LString "::1")) (EVar "False")) (ETuple (ELit (LString "::ffff:0:1")) (EVar "False")))))
(DTest false "isLoopback covers 127.0.0.0/8 and ::1" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isLoopback"))) (EVar "isLoopback")) (EListLit (ETuple (ELit (LString "126.255.255.255")) (EVar "False")) (ETuple (ELit (LString "127.0.0.0")) (EVar "True")) (ETuple (ELit (LString "127.0.0.1")) (EVar "True")) (ETuple (ELit (LString "127.255.255.255")) (EVar "True")) (ETuple (ELit (LString "128.0.0.0")) (EVar "False")) (ETuple (ELit (LString "::1")) (EVar "True")) (ETuple (ELit (LString "::")) (EVar "False")) (ETuple (ELit (LString "::2")) (EVar "False")) (ETuple (ELit (LString "1::1")) (EVar "False")))))
(DTest false "isPrivate covers RFC 1918 and fc00::/7" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isPrivate"))) (EVar "isPrivate")) (EListLit (ETuple (ELit (LString "9.255.255.255")) (EVar "False")) (ETuple (ELit (LString "10.0.0.0")) (EVar "True")) (ETuple (ELit (LString "10.255.255.255")) (EVar "True")) (ETuple (ELit (LString "11.0.0.0")) (EVar "False")) (ETuple (ELit (LString "172.15.255.255")) (EVar "False")) (ETuple (ELit (LString "172.16.0.0")) (EVar "True")) (ETuple (ELit (LString "172.31.255.255")) (EVar "True")) (ETuple (ELit (LString "172.32.0.0")) (EVar "False")) (ETuple (ELit (LString "192.167.255.255")) (EVar "False")) (ETuple (ELit (LString "192.168.0.0")) (EVar "True")) (ETuple (ELit (LString "192.168.255.255")) (EVar "True")) (ETuple (ELit (LString "192.169.0.0")) (EVar "False")) (ETuple (ELit (LString "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "fc00::")) (EVar "True")) (ETuple (ELit (LString "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")) (ETuple (ELit (LString "fe00::")) (EVar "False")))))
(DTest false "isLinkLocal covers 169.254.0.0/16 and fe80::/10" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isLinkLocal"))) (EVar "isLinkLocal")) (EListLit (ETuple (ELit (LString "169.253.255.255")) (EVar "False")) (ETuple (ELit (LString "169.254.0.0")) (EVar "True")) (ETuple (ELit (LString "169.254.255.255")) (EVar "True")) (ETuple (ELit (LString "169.255.0.0")) (EVar "False")) (ETuple (ELit (LString "fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "fe80::")) (EVar "True")) (ETuple (ELit (LString "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")) (ETuple (ELit (LString "fec0::")) (EVar "False")))))
(DTest false "isMulticast covers 224.0.0.0/4 and ff00::/8" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isMulticast"))) (EVar "isMulticast")) (EListLit (ETuple (ELit (LString "223.255.255.255")) (EVar "False")) (ETuple (ELit (LString "224.0.0.0")) (EVar "True")) (ETuple (ELit (LString "239.255.255.255")) (EVar "True")) (ETuple (ELit (LString "240.0.0.0")) (EVar "False")) (ETuple (ELit (LString "feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "ff00::")) (EVar "True")) (ETuple (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")))))
(DTest false "isBroadcast is 255.255.255.255 only" (EApp (EApp (EApp (EVar "classify") (ELit (LString "isBroadcast"))) (EVar "isBroadcast")) (EListLit (ETuple (ELit (LString "255.255.255.254")) (EVar "False")) (ETuple (ELit (LString "255.255.255.255")) (EVar "True")) (ETuple (ELit (LString "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")))))
(DProp false "parse reads the rendering back" ((pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EMethodRef "display") (EVar "a"))) (EApp (EVar "Some") (EVar "a"))))))
(DProp false "the rendering of a reparsed address is the same text" ((pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "parse") (EApp (EMethodRef "display") (EVar "a")))) (EApp (EVar "Some") (EApp (EMethodRef "display") (EVar "a")))))))
(DProp false "the fully written-out form parses to the same address" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "v6From") (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "expanded") (EVar "a"))) (EApp (EVar "Some") (EVar "a"))))))
(DProp false "fromBytes reads toBytes back" ((pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "fromBytes") (EApp (EVar "toBytes") (EVar "a"))) (EApp (EVar "Some") (EVar "a"))))))
(DProp false "the order is the family, then the bytes" ((pp "j" (TyCon "Int")) (pp "ms" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int")) (pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "addrFrom") (EVar "j")) (EVar "ms"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "addrFrom") (EVar "k")) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EMethodRef "compare") (ETuple (EApp (EVar "family") (EVar "a")) (EApp (EVar "byteList") (EVar "a")))) (ETuple (EApp (EVar "family") (EVar "b")) (EApp (EVar "byteList") (EVar "b"))))))))
(DProp false "addresses parsed from different texts hash equally when equal" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "v6From") (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EMethodRef "hash")) (EApp (EVar "parse") (EApp (EVar "expanded") (EVar "a")))) (EApp (EVar "Some") (EApp (EMethodRef "hash") (EVar "a")))))))
(DProp false "a classifier answers for a mapped address as for the IPv4 inside" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "v4From") (EVar "ns"))) (DoLet false false (PVar "m") (EApp (EVar "mapped") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "unmap") (EVar "m")) (EVar "a")) (EBinOp "==" (EApp (EVar "isUnspecified") (EVar "m")) (EApp (EVar "isUnspecified") (EVar "a")))) (EBinOp "==" (EApp (EVar "isLoopback") (EVar "m")) (EApp (EVar "isLoopback") (EVar "a")))) (EBinOp "==" (EApp (EVar "isPrivate") (EVar "m")) (EApp (EVar "isPrivate") (EVar "a")))) (EBinOp "==" (EApp (EVar "isLinkLocal") (EVar "m")) (EApp (EVar "isLinkLocal") (EVar "a")))) (EBinOp "==" (EApp (EVar "isMulticast") (EVar "m")) (EApp (EVar "isMulticast") (EVar "a")))) (EBinOp "==" (EApp (EVar "isBroadcast") (EVar "m")) (EApp (EVar "isBroadcast") (EVar "a")))))))
