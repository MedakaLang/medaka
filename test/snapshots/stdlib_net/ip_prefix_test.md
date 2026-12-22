# META
source_lines=271
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/net/ip_prefix.mdk`.
--
-- The fixed rows are worked out by hand. The properties check `contains`
-- against a reading that compares the first bits of `toBytes` one bit at a
-- time, so they do not share the module's byte masks.

import bytes as B
import list.{take}
import net.ip_addr.{IpAddr, isPrivate, toBytes}
import net.ip_prefix.{IpPrefix, addr, bits, containing, contains}
import test.{Expectation, expectAll, expectEach, expectEqual, expectNone}
import u8 as U8
import u16 as U16

ip : String -> IpAddr
ip s = optionOrPanic "a test row's address parses: \{s}" (IpAddr.parse s)

net : String -> IpPrefix
net s = optionOrPanic "a test row's prefix parses: \{s}" (IpPrefix.parse s)

-- # Parsing

test "valid prefixes render canonically" =
  expectEach
    (map
      (row => (
        fst row,
        expectEqual (Some (snd row)) (map display (IpPrefix.parse (fst row))),
      ))
      [
        ("10.0.0.0/8", "10.0.0.0/8"),
        ("0.0.0.0/0", "0.0.0.0/0"),
        ("1.2.3.4/32", "1.2.3.4/32"),
        ("1.2.3.4/30", "1.2.3.4/30"),
        ("::/0", "::/0"),
        ("::1/128", "::1/128"),
        ("2001:DB8::/32", "2001:db8::/32"),
        ("fe80::/10", "fe80::/10"),
        ("::ffff:10.0.0.0/104", "::ffff:10.0.0.0/104"),
      ])

test "parse refuses host bits, bad lengths and stray text" =
  expectEach
    (map
      (s => (s, expectNone (IpPrefix.parse s)))
      [
        "10.1.0.0/8",
        "1.2.3.5/31",
        "2001:db8::/16",
        "::1/127",
        "10.0.0.0/33",
        "::/129",
        "10.0.0.0/-1",
        "10.0.0.0/+8",
        "10.0.0.0/08",
        "10.0.0.0/ 8",
        "10.0.0.0/8 ",
        "10.0.0.0/",
        "10.0.0.0",
        "/8",
        "10.0.0.0/8/8",
        "010.0.0.0/8",
        "[::]/0",
        "",
      ])

test "the accessors and Debug" =
  let p = net "192.168.0.0/16"
  expectAll [
    expectEqual (ip "192.168.0.0") (addr p),
    expectEqual 16 (bits p),
    expectEqual "IpPrefix 192.168.0.0/16" (debug p),
    expectEqual
      "Some (IpPrefix 2001:db8::/32)"
      (debug (IpPrefix.parse "2001:db8::/32")),
  ]

-- # Building from an address

test "containing clears the host bits" = expectAll [
  expectEqual
    (Some "192.168.7.0/24")
    (map display (containing 24 (ip "192.168.7.42"))),
  expectEqual
    (Some "0.0.0.0/0")
    (map display (containing 0 (ip "192.168.7.42"))),
  expectEqual
    (Some "192.168.7.42/32")
    (map display (containing 32 (ip "192.168.7.42"))),
  expectEqual
    (Some "10.0.0.0/7")
    (map display (containing 7 (ip "11.255.255.255"))),
  expectEqual
    (Some "2001:db8:1::/48")
    (map display (containing 48 (ip "2001:db8:1:2:3:4:5:6"))),
  expectEqual (Some "fe80::/9") (map display (containing 9 (ip "feff::1"))),
  expectEqual (Some "::/0") (map display (containing 0 (ip "ffff::"))),
  expectNone (containing (-1) (ip "1.2.3.4")),
  expectNone (containing 33 (ip "1.2.3.4")),
  expectNone (containing 129 (ip "::1")),
  expectEqual
    (Some (net "::ffff:1.2.3.4/128"))
    (containing 128 (ip "::ffff:1.2.3.4")),
]

-- # Membership

-- Rows of an address and whether it is in the network.
membership : String -> List (String, Bool) -> Expectation
membership p rows =
  expectEach
    (map
      (row => (
        "\{fst row} in \{p}",
        expectEqual (snd row) (contains (ip (fst row)) (net p)),
      ))
      rows)

test "an IPv4 network, plain and mapped addresses" = membership "10.0.0.0/8" [
  ("9.255.255.255", False),
  ("10.0.0.0", True),
  ("10.255.255.255", True),
  ("11.0.0.0", False),
  ("::ffff:9.255.255.255", False),
  ("::ffff:10.0.0.0", True),
  ("::ffff:10.255.255.255", True),
  ("::ffff:11.0.0.0", False),
  ("::a00:1", False),
  ("a00::", False),
]

test "a single-address network and the whole family" = expectAll [
  membership "1.2.3.4/32" [
    ("1.2.3.3", False),
    ("1.2.3.4", True),
    ("1.2.3.5", False),
  ],
  membership "0.0.0.0/0" [
    ("0.0.0.0", True),
    ("255.255.255.255", True),
    ("::", False),
  ],
  membership "::/0" [("::", True), ("ffff::", True), ("0.0.0.0", False)],
]

test "an IPv6 network" = membership "2001:db8::/32" [
  ("2001:db7:ffff:ffff:ffff:ffff:ffff:ffff", False),
  ("2001:db8::", True),
  ("2001:db8:ffff:ffff:ffff:ffff:ffff:ffff", True),
  ("2001:db9::", False),
  ("32.1.13.184", False),
]

test "a mapped network holds mapped addresses only" = membership
  "::ffff:0:0/96"
  [
    ("::ffff:10.0.0.1", True),
    ("::ffff:255.255.255.255", True),
    ("10.0.0.1", False),
    ("::fffe:0:0", False),
  ]

-- # Properties

-- An address from generated numbers: IPv4 when `k` is even.
genAddr : Int -> Int -> IpAddr
genAddr k a =
  if isEven k then
    IpAddr.v4
      (U8.truncate (a / 16777216))
      (U8.truncate (a / 65536))
      (U8.truncate (a / 256))
      (U8.truncate a)
  else
    IpAddr.v6
      (U16.truncate a)
      (U16.truncate k)
      0
      0
      0
      0
      (U16.truncate (a * k))
      (U16.truncate (a / 65536))

-- A length in range for the address, from a generated number.
lengthFor : IpAddr -> Int -> Int
lengthFor a n = (n % 129 + 129) % 129 % (8 * B.length (toBytes a) + 1)

-- The address's bits, most significant first.
bitList : IpAddr -> List Bool
bitList a = flatMap byteBits (toList (B.toArray (toBytes a)))

byteBits : Int -> List Bool
byteBits b = map (i => b / pow2 i % 2 == 1) [7, 6, 5, 4, 3, 2, 1, 0]

pow2 : Int -> Int
pow2 i = fold (acc _ => acc * 2) 1 [1..=i]

-- Whether two addresses of one family agree in their first `n` bits.
agreeIn : Int -> IpAddr -> IpAddr -> Bool
agreeIn n a b =
  B.length (toBytes a) == B.length (toBytes b)
    && take n (bitList a) == take n (bitList b)

prop "contains agrees with comparing the first bits" (j : Int) (x : Int) (k : Int) (y : Int) (n : Int) =
  let a = genAddr j x
  let b = if y % 3 == 0 then genAddr j (x + y / 3 % 4096) else genAddr k y
  match containing (lengthFor b n) b
    Some p => contains a p == agreeIn (bits p) a b
    None => False

prop "containing gives a network that holds the address" (k : Int) (x : Int) (n : Int) =
  let a = genAddr k x
  match containing (lengthFor a n) a
    Some p =>
      contains a p && bits p == lengthFor a n && agreeIn (bits p) (addr p) a
    None => False

prop "parse reads the rendering back" (k : Int) (x : Int) (n : Int) =
  let a = genAddr k x
  match containing (lengthFor a n) a
    Some p => IpPrefix.parse (display p) == Some p
    None => False

-- An address near the edges of the private networks: the first octet or
-- group comes from a short list around each boundary, and an IPv4 address
-- is mapped when `k` is divisible by 3.
edgeAddr : Int -> Int -> IpAddr
edgeAddr k x =
  let lead = pick [9, 10, 11, 171, 172, 173, 191, 192, 193] k
  let second = pick [15, 16, 31, 32, 167, 168, 169] (x / 7)
  let four =
    IpAddr.v4
      (U8.truncate lead)
      (U8.truncate second)
      (U8.truncate x)
      (U8.truncate (x / 256))
  let six =
    IpAddr.v6
      (U16.truncate (pick [0xfbff, 0xfc00, 0xfcff, 0xfdff, 0xfe00] x))
      0
      0
      0
      0
      0
      0
      (U16.truncate k)
  if isEven k then
    six
  else if k % 3 == 0 then
    IpAddr.v6
      0
      0
      0
      0
      0
      0xffff
      (U16.truncate (lead * 256 + second))
      (U16.truncate x)
  else
    four

pick : List Int -> Int -> Int
pick xs i = optionOr 0 (List.get ((i % length xs + length xs) % length xs) xs)

prop "isPrivate is membership in the private networks" (k : Int) (x : Int) =
  let a = edgeAddr k x
  isPrivate a
    == any
      (p => contains a (net p))
      ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseAlias ("list") "List"))
(DUse false (UseGroup ("net" "ip_addr") ((mem "IpAddr" false) (mem "isPrivate" false) (mem "toBytes" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("net" "ip_prefix") ((mem "IpPrefix" false) (mem "addr" false) (mem "bits" false) (mem "containing" false) (mem "contains" false))))
(DUse false (UseAlias ("net" "ip_prefix") "IpPrefix"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DTypeSig false "ip" (TyFun (TyCon "String") (TyCon "IpAddr")))
(DFunDef false "ip" ((PVar "s")) (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's address parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "IpAddr.parse") (EVar "s"))))
(DTypeSig false "net" (TyFun (TyCon "String") (TyCon "IpPrefix")))
(DFunDef false "net" ((PVar "s")) (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's prefix parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "IpPrefix.parse") (EVar "s"))))
(DTest false "valid prefixes render canonically" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "IpPrefix.parse") (EApp (EVar "fst") (EVar "row")))))))) (EListLit (ETuple (ELit (LString "10.0.0.0/8")) (ELit (LString "10.0.0.0/8"))) (ETuple (ELit (LString "0.0.0.0/0")) (ELit (LString "0.0.0.0/0"))) (ETuple (ELit (LString "1.2.3.4/32")) (ELit (LString "1.2.3.4/32"))) (ETuple (ELit (LString "1.2.3.4/30")) (ELit (LString "1.2.3.4/30"))) (ETuple (ELit (LString "::/0")) (ELit (LString "::/0"))) (ETuple (ELit (LString "::1/128")) (ELit (LString "::1/128"))) (ETuple (ELit (LString "2001:DB8::/32")) (ELit (LString "2001:db8::/32"))) (ETuple (ELit (LString "fe80::/10")) (ELit (LString "fe80::/10"))) (ETuple (ELit (LString "::ffff:10.0.0.0/104")) (ELit (LString "::ffff:10.0.0.0/104")))))))
(DTest false "parse refuses host bits, bad lengths and stray text" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "expectNone") (EApp (EVar "IpPrefix.parse") (EVar "s")))))) (EListLit (ELit (LString "10.1.0.0/8")) (ELit (LString "1.2.3.5/31")) (ELit (LString "2001:db8::/16")) (ELit (LString "::1/127")) (ELit (LString "10.0.0.0/33")) (ELit (LString "::/129")) (ELit (LString "10.0.0.0/-1")) (ELit (LString "10.0.0.0/+8")) (ELit (LString "10.0.0.0/08")) (ELit (LString "10.0.0.0/ 8")) (ELit (LString "10.0.0.0/8 ")) (ELit (LString "10.0.0.0/")) (ELit (LString "10.0.0.0")) (ELit (LString "/8")) (ELit (LString "10.0.0.0/8/8")) (ELit (LString "010.0.0.0/8")) (ELit (LString "[::]/0")) (ELit (LString ""))))))
(DTest false "the accessors and Debug" (EBlock (DoLet false false (PVar "p") (EApp (EVar "net") (ELit (LString "192.168.0.0/16")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "ip") (ELit (LString "192.168.0.0")))) (EApp (EVar "addr") (EVar "p"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 16))) (EApp (EVar "bits") (EVar "p"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "IpPrefix 192.168.0.0/16"))) (EApp (EVar "debug") (EVar "p"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (IpPrefix 2001:db8::/32)"))) (EApp (EVar "debug") (EApp (EVar "IpPrefix.parse") (ELit (LString "2001:db8::/32"))))))))))
(DTest false "containing clears the host bits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "192.168.7.0/24")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EVar "containing") (ELit (LInt 24))) (EApp (EVar "ip") (ELit (LString "192.168.7.42")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0.0.0.0/0")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EVar "containing") (ELit (LInt 0))) (EApp (EVar "ip") (ELit (LString "192.168.7.42")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "192.168.7.42/32")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EVar "containing") (ELit (LInt 32))) (EApp (EVar "ip") (ELit (LString "192.168.7.42")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "10.0.0.0/7")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EVar "containing") (ELit (LInt 7))) (EApp (EVar "ip") (ELit (LString "11.255.255.255")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "2001:db8:1::/48")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EVar "containing") (ELit (LInt 48))) (EApp (EVar "ip") (ELit (LString "2001:db8:1:2:3:4:5:6")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "fe80::/9")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EVar "containing") (ELit (LInt 9))) (EApp (EVar "ip") (ELit (LString "feff::1")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "::/0")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EVar "containing") (ELit (LInt 0))) (EApp (EVar "ip") (ELit (LString "ffff::")))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "containing") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "ip") (ELit (LString "1.2.3.4"))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "containing") (ELit (LInt 33))) (EApp (EVar "ip") (ELit (LString "1.2.3.4"))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "containing") (ELit (LInt 129))) (EApp (EVar "ip") (ELit (LString "::1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "net") (ELit (LString "::ffff:1.2.3.4/128"))))) (EApp (EApp (EVar "containing") (ELit (LInt 128))) (EApp (EVar "ip") (ELit (LString "::ffff:1.2.3.4"))))))))
(DTypeSig false "membership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyCon "Expectation"))))
(DFunDef false "membership" ((PVar "p") (PVar "rows")) (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "row")))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "snd") (EVar "row"))) (EApp (EApp (EVar "contains") (EApp (EVar "ip") (EApp (EVar "fst") (EVar "row")))) (EApp (EVar "net") (EVar "p"))))))) (EVar "rows"))))
(DTest false "an IPv4 network, plain and mapped addresses" (EApp (EApp (EVar "membership") (ELit (LString "10.0.0.0/8"))) (EListLit (ETuple (ELit (LString "9.255.255.255")) (EVar "False")) (ETuple (ELit (LString "10.0.0.0")) (EVar "True")) (ETuple (ELit (LString "10.255.255.255")) (EVar "True")) (ETuple (ELit (LString "11.0.0.0")) (EVar "False")) (ETuple (ELit (LString "::ffff:9.255.255.255")) (EVar "False")) (ETuple (ELit (LString "::ffff:10.0.0.0")) (EVar "True")) (ETuple (ELit (LString "::ffff:10.255.255.255")) (EVar "True")) (ETuple (ELit (LString "::ffff:11.0.0.0")) (EVar "False")) (ETuple (ELit (LString "::a00:1")) (EVar "False")) (ETuple (ELit (LString "a00::")) (EVar "False")))))
(DTest false "a single-address network and the whole family" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "membership") (ELit (LString "1.2.3.4/32"))) (EListLit (ETuple (ELit (LString "1.2.3.3")) (EVar "False")) (ETuple (ELit (LString "1.2.3.4")) (EVar "True")) (ETuple (ELit (LString "1.2.3.5")) (EVar "False")))) (EApp (EApp (EVar "membership") (ELit (LString "0.0.0.0/0"))) (EListLit (ETuple (ELit (LString "0.0.0.0")) (EVar "True")) (ETuple (ELit (LString "255.255.255.255")) (EVar "True")) (ETuple (ELit (LString "::")) (EVar "False")))) (EApp (EApp (EVar "membership") (ELit (LString "::/0"))) (EListLit (ETuple (ELit (LString "::")) (EVar "True")) (ETuple (ELit (LString "ffff::")) (EVar "True")) (ETuple (ELit (LString "0.0.0.0")) (EVar "False")))))))
(DTest false "an IPv6 network" (EApp (EApp (EVar "membership") (ELit (LString "2001:db8::/32"))) (EListLit (ETuple (ELit (LString "2001:db7:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "2001:db8::")) (EVar "True")) (ETuple (ELit (LString "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")) (ETuple (ELit (LString "2001:db9::")) (EVar "False")) (ETuple (ELit (LString "32.1.13.184")) (EVar "False")))))
(DTest false "a mapped network holds mapped addresses only" (EApp (EApp (EVar "membership") (ELit (LString "::ffff:0:0/96"))) (EListLit (ETuple (ELit (LString "::ffff:10.0.0.1")) (EVar "True")) (ETuple (ELit (LString "::ffff:255.255.255.255")) (EVar "True")) (ETuple (ELit (LString "10.0.0.1")) (EVar "False")) (ETuple (ELit (LString "::fffe:0:0")) (EVar "False")))))
(DTypeSig false "genAddr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "IpAddr"))))
(DFunDef false "genAddr" ((PVar "k") (PVar "a")) (EIf (EApp (EVar "isEven") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 16777216))))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 65536))))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 256))))) (EApp (EVar "U8.truncate") (EVar "a"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (EApp (EVar "U16.truncate") (EVar "a"))) (EApp (EVar "U16.truncate") (EVar "k"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EBinOp "*" (EVar "a") (EVar "k")))) (EApp (EVar "U16.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 65536)))))))
(DTypeSig false "lengthFor" (TyFun (TyCon "IpAddr") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lengthFor" ((PVar "a") (PVar "n")) (EBinOp "%" (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 129))) (ELit (LInt 129))) (ELit (LInt 129))) (EBinOp "+" (EBinOp "*" (ELit (LInt 8)) (EApp (EVar "B.length") (EApp (EVar "toBytes") (EVar "a")))) (ELit (LInt 1)))))
(DTypeSig false "bitList" (TyFun (TyCon "IpAddr") (TyApp (TyCon "List") (TyCon "Bool"))))
(DFunDef false "bitList" ((PVar "a")) (EApp (EApp (EVar "flatMap") (EVar "byteBits")) (EApp (EVar "toList") (EApp (EVar "B.toArray") (EApp (EVar "toBytes") (EVar "a"))))))
(DTypeSig false "byteBits" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool"))))
(DFunDef false "byteBits" ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "b") (EApp (EVar "pow2") (EVar "i"))) (ELit (LInt 2))) (ELit (LInt 1))))) (EListLit (ELit (LInt 7)) (ELit (LInt 6)) (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))))
(DTypeSig false "pow2" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "pow2" ((PVar "i")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") PWild) (EBinOp "*" (EVar "acc") (ELit (LInt 2))))) (ELit (LInt 1))) (ERangeList (ELit (LInt 1)) (EVar "i") true)))
(DTypeSig false "agreeIn" (TyFun (TyCon "Int") (TyFun (TyCon "IpAddr") (TyFun (TyCon "IpAddr") (TyCon "Bool")))))
(DFunDef false "agreeIn" ((PVar "n") (PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "B.length") (EApp (EVar "toBytes") (EVar "a"))) (EApp (EVar "B.length") (EApp (EVar "toBytes") (EVar "b")))) (EBinOp "==" (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "bitList") (EVar "a"))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "bitList") (EVar "b"))))))
(DProp false "contains agrees with comparing the first bits" ((pp "j" (TyCon "Int")) (pp "x" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "y" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "genAddr") (EVar "j")) (EVar "x"))) (DoLet false false (PVar "b") (EIf (EBinOp "==" (EBinOp "%" (EVar "y") (ELit (LInt 3))) (ELit (LInt 0))) (EApp (EApp (EVar "genAddr") (EVar "j")) (EBinOp "+" (EVar "x") (EBinOp "%" (EBinOp "/" (EVar "y") (ELit (LInt 3))) (ELit (LInt 4096))))) (EApp (EApp (EVar "genAddr") (EVar "k")) (EVar "y")))) (DoExpr (EMatch (EApp (EApp (EVar "containing") (EApp (EApp (EVar "lengthFor") (EVar "b")) (EVar "n"))) (EVar "b")) (arm (PCon "Some" (PVar "p")) () (EBinOp "==" (EApp (EApp (EVar "contains") (EVar "a")) (EVar "p")) (EApp (EApp (EApp (EVar "agreeIn") (EApp (EVar "bits") (EVar "p"))) (EVar "a")) (EVar "b")))) (arm (PCon "None") () (EVar "False"))))))
(DProp false "containing gives a network that holds the address" ((pp "k" (TyCon "Int")) (pp "x" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "genAddr") (EVar "k")) (EVar "x"))) (DoExpr (EMatch (EApp (EApp (EVar "containing") (EApp (EApp (EVar "lengthFor") (EVar "a")) (EVar "n"))) (EVar "a")) (arm (PCon "Some" (PVar "p")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "a")) (EVar "p")) (EBinOp "==" (EApp (EVar "bits") (EVar "p")) (EApp (EApp (EVar "lengthFor") (EVar "a")) (EVar "n")))) (EApp (EApp (EApp (EVar "agreeIn") (EApp (EVar "bits") (EVar "p"))) (EApp (EVar "addr") (EVar "p"))) (EVar "a")))) (arm (PCon "None") () (EVar "False"))))))
(DProp false "parse reads the rendering back" ((pp "k" (TyCon "Int")) (pp "x" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "genAddr") (EVar "k")) (EVar "x"))) (DoExpr (EMatch (EApp (EApp (EVar "containing") (EApp (EApp (EVar "lengthFor") (EVar "a")) (EVar "n"))) (EVar "a")) (arm (PCon "Some" (PVar "p")) () (EBinOp "==" (EApp (EVar "IpPrefix.parse") (EApp (EVar "display") (EVar "p"))) (EApp (EVar "Some") (EVar "p")))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "edgeAddr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "IpAddr"))))
(DFunDef false "edgeAddr" ((PVar "k") (PVar "x")) (EBlock (DoLet false false (PVar "lead") (EApp (EApp (EVar "pick") (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 171)) (ELit (LInt 172)) (ELit (LInt 173)) (ELit (LInt 191)) (ELit (LInt 192)) (ELit (LInt 193)))) (EVar "k"))) (DoLet false false (PVar "second") (EApp (EApp (EVar "pick") (EListLit (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 167)) (ELit (LInt 168)) (ELit (LInt 169)))) (EBinOp "/" (EVar "x") (ELit (LInt 7))))) (DoLet false false (PVar "four") (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (EApp (EVar "U8.truncate") (EVar "lead"))) (EApp (EVar "U8.truncate") (EVar "second"))) (EApp (EVar "U8.truncate") (EVar "x"))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "x") (ELit (LInt 256)))))) (DoLet false false (PVar "six") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (EApp (EVar "U16.truncate") (EApp (EApp (EVar "pick") (EListLit (ELit (LInt 64511)) (ELit (LInt 64512)) (ELit (LInt 64767)) (ELit (LInt 65023)) (ELit (LInt 65024)))) (EVar "x")))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EVar "k")))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "k")) (EVar "six") (EIf (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 65535))) (EApp (EVar "U16.truncate") (EBinOp "+" (EBinOp "*" (EVar "lead") (ELit (LInt 256))) (EVar "second")))) (EApp (EVar "U16.truncate") (EVar "x"))) (EVar "four"))))))
(DTypeSig false "pick" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "pick" ((PVar "xs") (PVar "i")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "List.get") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "i") (EApp (EVar "length") (EVar "xs"))) (EApp (EVar "length") (EVar "xs"))) (EApp (EVar "length") (EVar "xs")))) (EVar "xs"))))
(DProp false "isPrivate is membership in the private networks" ((pp "k" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "edgeAddr") (EVar "k")) (EVar "x"))) (DoExpr (EBinOp "==" (EApp (EVar "isPrivate") (EVar "a")) (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EVar "a")) (EApp (EVar "net") (EVar "p"))))) (EListLit (ELit (LString "10.0.0.0/8")) (ELit (LString "172.16.0.0/12")) (ELit (LString "192.168.0.0/16")) (ELit (LString "fc00::/7"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseAlias ("list") "List"))
(DUse false (UseGroup ("net" "ip_addr") ((mem "IpAddr" false) (mem "isPrivate" false) (mem "toBytes" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("net" "ip_prefix") ((mem "IpPrefix" false) (mem "addr" false) (mem "bits" false) (mem "containing" false) (mem "contains" false))))
(DUse false (UseAlias ("net" "ip_prefix") "IpPrefix"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DTypeSig false "ip" (TyFun (TyCon "String") (TyCon "IpAddr")))
(DFunDef false "ip" ((PVar "s")) (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's address parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "IpAddr.parse") (EVar "s"))))
(DTypeSig false "net" (TyFun (TyCon "String") (TyCon "IpPrefix")))
(DFunDef false "net" ((PVar "s")) (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's prefix parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "IpPrefix.parse") (EVar "s"))))
(DTest false "valid prefixes render canonically" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "IpPrefix.parse") (EApp (EVar "fst") (EVar "row")))))))) (EListLit (ETuple (ELit (LString "10.0.0.0/8")) (ELit (LString "10.0.0.0/8"))) (ETuple (ELit (LString "0.0.0.0/0")) (ELit (LString "0.0.0.0/0"))) (ETuple (ELit (LString "1.2.3.4/32")) (ELit (LString "1.2.3.4/32"))) (ETuple (ELit (LString "1.2.3.4/30")) (ELit (LString "1.2.3.4/30"))) (ETuple (ELit (LString "::/0")) (ELit (LString "::/0"))) (ETuple (ELit (LString "::1/128")) (ELit (LString "::1/128"))) (ETuple (ELit (LString "2001:DB8::/32")) (ELit (LString "2001:db8::/32"))) (ETuple (ELit (LString "fe80::/10")) (ELit (LString "fe80::/10"))) (ETuple (ELit (LString "::ffff:10.0.0.0/104")) (ELit (LString "::ffff:10.0.0.0/104")))))))
(DTest false "parse refuses host bits, bad lengths and stray text" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "expectNone") (EApp (EVar "IpPrefix.parse") (EVar "s")))))) (EListLit (ELit (LString "10.1.0.0/8")) (ELit (LString "1.2.3.5/31")) (ELit (LString "2001:db8::/16")) (ELit (LString "::1/127")) (ELit (LString "10.0.0.0/33")) (ELit (LString "::/129")) (ELit (LString "10.0.0.0/-1")) (ELit (LString "10.0.0.0/+8")) (ELit (LString "10.0.0.0/08")) (ELit (LString "10.0.0.0/ 8")) (ELit (LString "10.0.0.0/8 ")) (ELit (LString "10.0.0.0/")) (ELit (LString "10.0.0.0")) (ELit (LString "/8")) (ELit (LString "10.0.0.0/8/8")) (ELit (LString "010.0.0.0/8")) (ELit (LString "[::]/0")) (ELit (LString ""))))))
(DTest false "the accessors and Debug" (EBlock (DoLet false false (PVar "p") (EApp (EVar "net") (ELit (LString "192.168.0.0/16")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "ip") (ELit (LString "192.168.0.0")))) (EApp (EVar "addr") (EVar "p"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 16))) (EApp (EVar "bits") (EVar "p"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "IpPrefix 192.168.0.0/16"))) (EApp (EMethodRef "debug") (EVar "p"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (IpPrefix 2001:db8::/32)"))) (EApp (EMethodRef "debug") (EApp (EVar "IpPrefix.parse") (ELit (LString "2001:db8::/32"))))))))))
(DTest false "containing clears the host bits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "192.168.7.0/24")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EVar "containing") (ELit (LInt 24))) (EApp (EVar "ip") (ELit (LString "192.168.7.42")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0.0.0.0/0")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EVar "containing") (ELit (LInt 0))) (EApp (EVar "ip") (ELit (LString "192.168.7.42")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "192.168.7.42/32")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EVar "containing") (ELit (LInt 32))) (EApp (EVar "ip") (ELit (LString "192.168.7.42")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "10.0.0.0/7")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EVar "containing") (ELit (LInt 7))) (EApp (EVar "ip") (ELit (LString "11.255.255.255")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "2001:db8:1::/48")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EVar "containing") (ELit (LInt 48))) (EApp (EVar "ip") (ELit (LString "2001:db8:1:2:3:4:5:6")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "fe80::/9")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EVar "containing") (ELit (LInt 9))) (EApp (EVar "ip") (ELit (LString "feff::1")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "::/0")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EVar "containing") (ELit (LInt 0))) (EApp (EVar "ip") (ELit (LString "ffff::")))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "containing") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "ip") (ELit (LString "1.2.3.4"))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "containing") (ELit (LInt 33))) (EApp (EVar "ip") (ELit (LString "1.2.3.4"))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "containing") (ELit (LInt 129))) (EApp (EVar "ip") (ELit (LString "::1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "net") (ELit (LString "::ffff:1.2.3.4/128"))))) (EApp (EApp (EVar "containing") (ELit (LInt 128))) (EApp (EVar "ip") (ELit (LString "::ffff:1.2.3.4"))))))))
(DTypeSig false "membership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyCon "Expectation"))))
(DFunDef false "membership" ((PVar "p") (PVar "rows")) (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "row")))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "snd") (EVar "row"))) (EApp (EApp (EVar "contains") (EApp (EVar "ip") (EApp (EVar "fst") (EVar "row")))) (EApp (EVar "net") (EVar "p"))))))) (EVar "rows"))))
(DTest false "an IPv4 network, plain and mapped addresses" (EApp (EApp (EVar "membership") (ELit (LString "10.0.0.0/8"))) (EListLit (ETuple (ELit (LString "9.255.255.255")) (EVar "False")) (ETuple (ELit (LString "10.0.0.0")) (EVar "True")) (ETuple (ELit (LString "10.255.255.255")) (EVar "True")) (ETuple (ELit (LString "11.0.0.0")) (EVar "False")) (ETuple (ELit (LString "::ffff:9.255.255.255")) (EVar "False")) (ETuple (ELit (LString "::ffff:10.0.0.0")) (EVar "True")) (ETuple (ELit (LString "::ffff:10.255.255.255")) (EVar "True")) (ETuple (ELit (LString "::ffff:11.0.0.0")) (EVar "False")) (ETuple (ELit (LString "::a00:1")) (EVar "False")) (ETuple (ELit (LString "a00::")) (EVar "False")))))
(DTest false "a single-address network and the whole family" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "membership") (ELit (LString "1.2.3.4/32"))) (EListLit (ETuple (ELit (LString "1.2.3.3")) (EVar "False")) (ETuple (ELit (LString "1.2.3.4")) (EVar "True")) (ETuple (ELit (LString "1.2.3.5")) (EVar "False")))) (EApp (EApp (EVar "membership") (ELit (LString "0.0.0.0/0"))) (EListLit (ETuple (ELit (LString "0.0.0.0")) (EVar "True")) (ETuple (ELit (LString "255.255.255.255")) (EVar "True")) (ETuple (ELit (LString "::")) (EVar "False")))) (EApp (EApp (EVar "membership") (ELit (LString "::/0"))) (EListLit (ETuple (ELit (LString "::")) (EVar "True")) (ETuple (ELit (LString "ffff::")) (EVar "True")) (ETuple (ELit (LString "0.0.0.0")) (EVar "False")))))))
(DTest false "an IPv6 network" (EApp (EApp (EVar "membership") (ELit (LString "2001:db8::/32"))) (EListLit (ETuple (ELit (LString "2001:db7:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "False")) (ETuple (ELit (LString "2001:db8::")) (EVar "True")) (ETuple (ELit (LString "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff")) (EVar "True")) (ETuple (ELit (LString "2001:db9::")) (EVar "False")) (ETuple (ELit (LString "32.1.13.184")) (EVar "False")))))
(DTest false "a mapped network holds mapped addresses only" (EApp (EApp (EVar "membership") (ELit (LString "::ffff:0:0/96"))) (EListLit (ETuple (ELit (LString "::ffff:10.0.0.1")) (EVar "True")) (ETuple (ELit (LString "::ffff:255.255.255.255")) (EVar "True")) (ETuple (ELit (LString "10.0.0.1")) (EVar "False")) (ETuple (ELit (LString "::fffe:0:0")) (EVar "False")))))
(DTypeSig false "genAddr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "IpAddr"))))
(DFunDef false "genAddr" ((PVar "k") (PVar "a")) (EIf (EApp (EVar "isEven") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 16777216))))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 65536))))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 256))))) (EApp (EVar "U8.truncate") (EVar "a"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (EApp (EVar "U16.truncate") (EVar "a"))) (EApp (EVar "U16.truncate") (EVar "k"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EBinOp "*" (EVar "a") (EVar "k")))) (EApp (EVar "U16.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 65536)))))))
(DTypeSig false "lengthFor" (TyFun (TyCon "IpAddr") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lengthFor" ((PVar "a") (PVar "n")) (EBinOp "%" (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 129))) (ELit (LInt 129))) (ELit (LInt 129))) (EBinOp "+" (EBinOp "*" (ELit (LInt 8)) (EApp (EVar "B.length") (EApp (EVar "toBytes") (EVar "a")))) (ELit (LInt 1)))))
(DTypeSig false "bitList" (TyFun (TyCon "IpAddr") (TyApp (TyCon "List") (TyCon "Bool"))))
(DFunDef false "bitList" ((PVar "a")) (EApp (EApp (EDictApp "flatMap") (EVar "byteBits")) (EApp (EMethodRef "toList") (EApp (EVar "B.toArray") (EApp (EVar "toBytes") (EVar "a"))))))
(DTypeSig false "byteBits" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Bool"))))
(DFunDef false "byteBits" ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EVar "b") (EApp (EVar "pow2") (EVar "i"))) (ELit (LInt 2))) (ELit (LInt 1))))) (EListLit (ELit (LInt 7)) (ELit (LInt 6)) (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))))
(DTypeSig false "pow2" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "pow2" ((PVar "i")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") PWild) (EBinOp "*" (EVar "acc") (ELit (LInt 2))))) (ELit (LInt 1))) (ERangeList (ELit (LInt 1)) (EVar "i") true)))
(DTypeSig false "agreeIn" (TyFun (TyCon "Int") (TyFun (TyCon "IpAddr") (TyFun (TyCon "IpAddr") (TyCon "Bool")))))
(DFunDef false "agreeIn" ((PVar "n") (PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "B.length") (EApp (EVar "toBytes") (EVar "a"))) (EApp (EVar "B.length") (EApp (EVar "toBytes") (EVar "b")))) (EBinOp "==" (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "bitList") (EVar "a"))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "bitList") (EVar "b"))))))
(DProp false "contains agrees with comparing the first bits" ((pp "j" (TyCon "Int")) (pp "x" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "y" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "genAddr") (EVar "j")) (EVar "x"))) (DoLet false false (PVar "b") (EIf (EBinOp "==" (EBinOp "%" (EVar "y") (ELit (LInt 3))) (ELit (LInt 0))) (EApp (EApp (EVar "genAddr") (EVar "j")) (EBinOp "+" (EVar "x") (EBinOp "%" (EBinOp "/" (EVar "y") (ELit (LInt 3))) (ELit (LInt 4096))))) (EApp (EApp (EVar "genAddr") (EVar "k")) (EVar "y")))) (DoExpr (EMatch (EApp (EApp (EVar "containing") (EApp (EApp (EVar "lengthFor") (EVar "b")) (EVar "n"))) (EVar "b")) (arm (PCon "Some" (PVar "p")) () (EBinOp "==" (EApp (EApp (EVar "contains") (EVar "a")) (EVar "p")) (EApp (EApp (EApp (EVar "agreeIn") (EApp (EVar "bits") (EVar "p"))) (EVar "a")) (EVar "b")))) (arm (PCon "None") () (EVar "False"))))))
(DProp false "containing gives a network that holds the address" ((pp "k" (TyCon "Int")) (pp "x" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "genAddr") (EVar "k")) (EVar "x"))) (DoExpr (EMatch (EApp (EApp (EVar "containing") (EApp (EApp (EVar "lengthFor") (EVar "a")) (EVar "n"))) (EVar "a")) (arm (PCon "Some" (PVar "p")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "a")) (EVar "p")) (EBinOp "==" (EApp (EVar "bits") (EVar "p")) (EApp (EApp (EVar "lengthFor") (EVar "a")) (EVar "n")))) (EApp (EApp (EApp (EVar "agreeIn") (EApp (EVar "bits") (EVar "p"))) (EApp (EVar "addr") (EVar "p"))) (EVar "a")))) (arm (PCon "None") () (EVar "False"))))))
(DProp false "parse reads the rendering back" ((pp "k" (TyCon "Int")) (pp "x" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "genAddr") (EVar "k")) (EVar "x"))) (DoExpr (EMatch (EApp (EApp (EVar "containing") (EApp (EApp (EVar "lengthFor") (EVar "a")) (EVar "n"))) (EVar "a")) (arm (PCon "Some" (PVar "p")) () (EBinOp "==" (EApp (EVar "IpPrefix.parse") (EApp (EMethodRef "display") (EVar "p"))) (EApp (EVar "Some") (EVar "p")))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "edgeAddr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "IpAddr"))))
(DFunDef false "edgeAddr" ((PVar "k") (PVar "x")) (EBlock (DoLet false false (PVar "lead") (EApp (EApp (EVar "pick") (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 171)) (ELit (LInt 172)) (ELit (LInt 173)) (ELit (LInt 191)) (ELit (LInt 192)) (ELit (LInt 193)))) (EVar "k"))) (DoLet false false (PVar "second") (EApp (EApp (EVar "pick") (EListLit (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 167)) (ELit (LInt 168)) (ELit (LInt 169)))) (EBinOp "/" (EVar "x") (ELit (LInt 7))))) (DoLet false false (PVar "four") (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (EApp (EVar "U8.truncate") (EVar "lead"))) (EApp (EVar "U8.truncate") (EVar "second"))) (EApp (EVar "U8.truncate") (EVar "x"))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "x") (ELit (LInt 256)))))) (DoLet false false (PVar "six") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (EApp (EVar "U16.truncate") (EApp (EApp (EVar "pick") (EListLit (ELit (LInt 64511)) (ELit (LInt 64512)) (ELit (LInt 64767)) (ELit (LInt 65023)) (ELit (LInt 65024)))) (EVar "x")))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EVar "k")))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "k")) (EVar "six") (EIf (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 65535))) (EApp (EVar "U16.truncate") (EBinOp "+" (EBinOp "*" (EVar "lead") (ELit (LInt 256))) (EVar "second")))) (EApp (EVar "U16.truncate") (EVar "x"))) (EVar "four"))))))
(DTypeSig false "pick" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "pick" ((PVar "xs") (PVar "i")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "List.get") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "i") (EApp (EMethodRef "length") (EVar "xs"))) (EApp (EMethodRef "length") (EVar "xs"))) (EApp (EMethodRef "length") (EVar "xs")))) (EVar "xs"))))
(DProp false "isPrivate is membership in the private networks" ((pp "k" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "edgeAddr") (EVar "k")) (EVar "x"))) (DoExpr (EBinOp "==" (EApp (EVar "isPrivate") (EVar "a")) (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EVar "a")) (EApp (EVar "net") (EVar "p"))))) (EListLit (ELit (LString "10.0.0.0/8")) (ELit (LString "172.16.0.0/12")) (ELit (LString "192.168.0.0/16")) (ELit (LString "fc00::/7"))))))))
