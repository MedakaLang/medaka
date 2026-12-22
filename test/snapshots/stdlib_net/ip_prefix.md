# META
source_lines=116
stages=DESUGAR,MARK
# SOURCE
{- | IP networks written as an address and a prefix length, `10.0.0.0/8`.

   An `IpPrefix` (a CIDR block) is the set of addresses that agree with its
   network address in the first `bits` bits. The network address has every
   bit after those zero, so each network has one value and one text:
   `parse` refuses `10.1.0.0/8`, and `containing` clears the host bits of
   an address to give the network around it.

   `contains` tests membership. An IPv4-mapped IPv6 address is in an IPv4
   network when the IPv4 address inside it is, as the classifiers of
   `net.ip_addr` answer for it. -}

import array as Array
import bytes as B
import int as Int
import list.{mapWithIndex}
import net.ip_addr.{Family(..), IpAddr, family, fromBytes, toBytes, unmap}
import string.{splitOnce}

{- | A network: an address whose bits after the first `bits` are zero, and
   that count. Build one with `parse` or `containing`. -}
export data IpPrefix = IpPrefix IpAddr Int deriving (Eq, Ord, Hashable)

{- | The network written in `s` as `addr/bits`, or `None`.

   The address is read by `net.ip_addr.parse`, and `bits` is decimal with no
   sign and no leading zero, at most 32 for IPv4 and 128 for IPv6. `None`
   when any bit of the address after the first `bits` is set.

   > map display (parse "2001:DB8::/32")
   Some "2001:db8::/32"
   > parse "10.1.0.0/8"
   None -}
export
parse : String -> Option IpPrefix
parse s = do
  (addrText, bitsText) <- splitOnce "/" s
  a <- IpAddr.parse addrText
  n <- Int.parse bitsText
  p <- if display n == bitsText then containing n a else None
  if addr p == a then Some p else None

{- | The network of `bits` bits that contains `ip`, its host bits cleared.

   `None` when `bits` is negative or longer than the address.

   > map display (containing 24 (IpAddr.v4 192 168 7 42))
   Some "192.168.7.0/24" -}
export
containing : Int -> IpAddr -> Option IpPrefix
containing bits ip =
  -- Every prefix is built here, so its address is always the network
  -- address: no bit after the first `bits` is set.
  if bits < 0 || bits > widthOf ip then
    None
  else
    Some (IpPrefix (masked bits ip) bits)

-- | The network address, `10.0.0.0` for `10.0.0.0/8`.
export
addr : IpPrefix -> IpAddr
addr (IpPrefix a _) = a

-- | The prefix length, `8` for `10.0.0.0/8`.
export
bits : IpPrefix -> Int
bits (IpPrefix _ n) = n

{- | Whether `ip` is in the network `network`.

   An address of the other family is never in it, except that an
   IPv4-mapped address is tested as the IPv4 address inside it against an
   IPv4 network.

   > map (contains (IpAddr.v4 10 1 2 3)) (parse "10.0.0.0/8")
   Some True -}
export
contains : IpAddr -> IpPrefix -> Bool
contains ip network =
  let probe = if family (addr network) == V4 then unmap ip else ip
  family probe == family (addr network)
    && masked (bits network) probe == addr network

widthOf : IpAddr -> Int
widthOf ip = match family ip
  V4 => 32
  V6 => 128

-- The address with every bit after the first `n` cleared.
masked : Int -> IpAddr -> IpAddr
masked n ip =
  let kept =
    mapWithIndex
      (i b => bitAnd b (byteMask (n - 8 * i)))
      (toList (B.toArray (toBytes ip)))
  optionOrPanic
    "a masked address has the length of the address"
    (fromBytes (B.fromArrayAssumeByteDomain (Array.fromList kept)))

-- The mask of a byte whose first `k` bits are kept.
byteMask : Int -> Int
byteMask k =
  if k <= 0 then
    0
  else if k >= 8 then
    255
  else
    bitAnd 255 (shiftLeft 255 (8 - k))

-- # Instances

export impl Display IpPrefix where
  display p = "\{addr p}/\{bits p}"

export impl Debug IpPrefix where
  debug p = "IpPrefix \{addr p}/\{bits p}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "Array"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false))))
(DUse false (UseGroup ("net" "ip_addr") ((mem "Family" true) (mem "IpAddr" false) (mem "family" false) (mem "fromBytes" false) (mem "toBytes" false) (mem "unmap" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DData Abstract "IpPrefix" () ((variant "IpPrefix" (ConPos (TyCon "IpAddr") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "IpPrefix")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpPrefix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "IpPrefix" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "IpPrefix")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpPrefix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "IpPrefix" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Hashable" ((TyCon "IpPrefix")) () ((im "hash" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IpPrefix" (PVar "$der$a0") (PVar "$der$a1")) () (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 0))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (EApp (EVar "$core.hash") (EVar "$der$a1"))))))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IpPrefix"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "/"))) (EVar "s"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "addrText") (PVar "bitsText")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "IpAddr.parse") (EVar "addrText"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "bitsText"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EApp (EVar "display") (EVar "n")) (EVar "bitsText")) (EApp (EApp (EVar "containing") (EVar "n")) (EVar "a")) (EVar "None"))) (ELam ((PVar "p")) (EIf (EBinOp "==" (EApp (EVar "addr") (EVar "p")) (EVar "a")) (EApp (EVar "Some") (EVar "p")) (EVar "None")))))))))))))
(DTypeSig true "containing" (TyFun (TyCon "Int") (TyFun (TyCon "IpAddr") (TyApp (TyCon "Option") (TyCon "IpPrefix")))))
(DFunDef false "containing" ((PVar "bits") (PVar "ip")) (EIf (EBinOp "||" (EBinOp "<" (EVar "bits") (ELit (LInt 0))) (EBinOp ">" (EVar "bits") (EApp (EVar "widthOf") (EVar "ip")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "IpPrefix") (EApp (EApp (EVar "masked") (EVar "bits")) (EVar "ip"))) (EVar "bits")))))
(DTypeSig true "addr" (TyFun (TyCon "IpPrefix") (TyCon "IpAddr")))
(DFunDef false "addr" ((PCon "IpPrefix" (PVar "a") PWild)) (EVar "a"))
(DTypeSig true "bits" (TyFun (TyCon "IpPrefix") (TyCon "Int")))
(DFunDef false "bits" ((PCon "IpPrefix" PWild (PVar "n"))) (EVar "n"))
(DTypeSig true "contains" (TyFun (TyCon "IpAddr") (TyFun (TyCon "IpPrefix") (TyCon "Bool"))))
(DFunDef false "contains" ((PVar "ip") (PVar "network")) (EBlock (DoLet false false (PVar "probe") (EIf (EBinOp "==" (EApp (EVar "family") (EApp (EVar "addr") (EVar "network"))) (EVar "V4")) (EApp (EVar "unmap") (EVar "ip")) (EVar "ip"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "family") (EVar "probe")) (EApp (EVar "family") (EApp (EVar "addr") (EVar "network")))) (EBinOp "==" (EApp (EApp (EVar "masked") (EApp (EVar "bits") (EVar "network"))) (EVar "probe")) (EApp (EVar "addr") (EVar "network")))))))
(DTypeSig false "widthOf" (TyFun (TyCon "IpAddr") (TyCon "Int")))
(DFunDef false "widthOf" ((PVar "ip")) (EMatch (EApp (EVar "family") (EVar "ip")) (arm (PCon "V4") () (ELit (LInt 32))) (arm (PCon "V6") () (ELit (LInt 128)))))
(DTypeSig false "masked" (TyFun (TyCon "Int") (TyFun (TyCon "IpAddr") (TyCon "IpAddr"))))
(DFunDef false "masked" ((PVar "n") (PVar "ip")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "b")) (EApp (EApp (EVar "bitAnd") (EVar "b")) (EApp (EVar "byteMask") (EBinOp "-" (EVar "n") (EBinOp "*" (ELit (LInt 8)) (EVar "i"))))))) (EApp (EVar "toList") (EApp (EVar "B.toArray") (EApp (EVar "toBytes") (EVar "ip")))))) (DoExpr (EApp (EApp (EVar "optionOrPanic") (ELit (LString "a masked address has the length of the address"))) (EApp (EVar "fromBytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "Array.fromList") (EVar "kept"))))))))
(DTypeSig false "byteMask" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "byteMask" ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp ">=" (EVar "k") (ELit (LInt 8))) (ELit (LInt 255)) (EApp (EApp (EVar "bitAnd") (ELit (LInt 255))) (EApp (EApp (EVar "shiftLeft") (ELit (LInt 255))) (EBinOp "-" (ELit (LInt 8)) (EVar "k")))))))
(DImpl true "Display" ((TyCon "IpPrefix")) () ((im "display" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "addr") (EVar "p")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "bits") (EVar "p")))) (ELit (LString ""))))))
(DImpl true "Debug" ((TyCon "IpPrefix")) () ((im "debug" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "IpPrefix ")) (EApp (EVar "$core.display") (EApp (EVar "addr") (EVar "p")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "bits") (EVar "p")))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "Array"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false))))
(DUse false (UseGroup ("net" "ip_addr") ((mem "Family" true) (mem "IpAddr" false) (mem "family" false) (mem "fromBytes" false) (mem "toBytes" false) (mem "unmap" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DData Abstract "IpPrefix" () ((variant "IpPrefix" (ConPos (TyCon "IpAddr") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "IpPrefix")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpPrefix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "IpPrefix" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "IpPrefix")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IpPrefix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "IpPrefix" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Hashable" ((TyCon "IpPrefix")) () ((im "hash" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IpPrefix" (PVar "$der$a0") (PVar "$der$a1")) () (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 0))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (EApp (EVar "$core.hash") (EVar "$der$a1"))))))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IpPrefix"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "/"))) (EVar "s"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "addrText") (PVar "bitsText")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "IpAddr.parse") (EVar "addrText"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "bitsText"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EApp (EMethodRef "display") (EVar "n")) (EVar "bitsText")) (EApp (EApp (EVar "containing") (EVar "n")) (EVar "a")) (EVar "None"))) (ELam ((PVar "p")) (EIf (EBinOp "==" (EApp (EVar "addr") (EVar "p")) (EVar "a")) (EApp (EVar "Some") (EVar "p")) (EVar "None")))))))))))))
(DTypeSig true "containing" (TyFun (TyCon "Int") (TyFun (TyCon "IpAddr") (TyApp (TyCon "Option") (TyCon "IpPrefix")))))
(DFunDef false "containing" ((PVar "bits") (PVar "ip")) (EIf (EBinOp "||" (EBinOp "<" (EVar "bits") (ELit (LInt 0))) (EBinOp ">" (EVar "bits") (EApp (EVar "widthOf") (EVar "ip")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "IpPrefix") (EApp (EApp (EVar "masked") (EVar "bits")) (EVar "ip"))) (EVar "bits")))))
(DTypeSig true "addr" (TyFun (TyCon "IpPrefix") (TyCon "IpAddr")))
(DFunDef false "addr" ((PCon "IpPrefix" (PVar "a") PWild)) (EVar "a"))
(DTypeSig true "bits" (TyFun (TyCon "IpPrefix") (TyCon "Int")))
(DFunDef false "bits" ((PCon "IpPrefix" PWild (PVar "n"))) (EVar "n"))
(DTypeSig true "contains" (TyFun (TyCon "IpAddr") (TyFun (TyCon "IpPrefix") (TyCon "Bool"))))
(DFunDef false "contains" ((PVar "ip") (PVar "network")) (EBlock (DoLet false false (PVar "probe") (EIf (EBinOp "==" (EApp (EVar "family") (EApp (EVar "addr") (EVar "network"))) (EVar "V4")) (EApp (EVar "unmap") (EVar "ip")) (EVar "ip"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "family") (EVar "probe")) (EApp (EVar "family") (EApp (EVar "addr") (EVar "network")))) (EBinOp "==" (EApp (EApp (EVar "masked") (EApp (EVar "bits") (EVar "network"))) (EVar "probe")) (EApp (EVar "addr") (EVar "network")))))))
(DTypeSig false "widthOf" (TyFun (TyCon "IpAddr") (TyCon "Int")))
(DFunDef false "widthOf" ((PVar "ip")) (EMatch (EApp (EVar "family") (EVar "ip")) (arm (PCon "V4") () (ELit (LInt 32))) (arm (PCon "V6") () (ELit (LInt 128)))))
(DTypeSig false "masked" (TyFun (TyCon "Int") (TyFun (TyCon "IpAddr") (TyCon "IpAddr"))))
(DFunDef false "masked" ((PVar "n") (PVar "ip")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "b")) (EApp (EApp (EVar "bitAnd") (EVar "b")) (EApp (EVar "byteMask") (EBinOp "-" (EVar "n") (EBinOp "*" (ELit (LInt 8)) (EVar "i"))))))) (EApp (EMethodRef "toList") (EApp (EVar "B.toArray") (EApp (EVar "toBytes") (EVar "ip")))))) (DoExpr (EApp (EApp (EVar "optionOrPanic") (ELit (LString "a masked address has the length of the address"))) (EApp (EVar "fromBytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EVar "Array.fromList") (EVar "kept"))))))))
(DTypeSig false "byteMask" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "byteMask" ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp ">=" (EVar "k") (ELit (LInt 8))) (ELit (LInt 255)) (EApp (EApp (EVar "bitAnd") (ELit (LInt 255))) (EApp (EApp (EVar "shiftLeft") (ELit (LInt 255))) (EBinOp "-" (ELit (LInt 8)) (EVar "k")))))))
(DImpl true "Display" ((TyCon "IpPrefix")) () ((im "display" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "addr") (EVar "p")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "bits") (EVar "p")))) (ELit (LString ""))))))
(DImpl true "Debug" ((TyCon "IpPrefix")) () ((im "debug" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "IpPrefix ")) (EApp (EVar "$core.display") (EApp (EVar "addr") (EVar "p")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "bits") (EVar "p")))) (ELit (LString ""))))))
