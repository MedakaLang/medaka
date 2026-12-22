# META
source_lines=71
stages=DESUGAR,MARK
# SOURCE
{- | An IP address and a port number.

   A `SocketAddr` names one end of a connection: a `net.ip_addr.IpAddr`
   and a port from `0` to `65535`. Its text form is `1.2.3.4:80` for IPv4
   and `[2001:db8::1]:80` for IPv6, the brackets keeping the address's
   colons apart from the port's. `display` gives that form, which agrees
   with `net.joinHostPort` on the address text, and `parse` reads it back.

   Build one with the record syntax,
   `SocketAddr { ip = IpAddr.loopbackV4, port = 8080 }`. A literal port must
   fit `U16`, so an out-of-range one is a compile-time error; convert a
   computed `Int` with `u16.tryFromInt`. -}

import net.ip_addr.{Family(..), IpAddr, family}
import int as Int
import string.{splitOnce, stripPrefix}
import u16 as U16

-- | An address and a port. Socket addresses compare by address, then port.
public export data SocketAddr = SocketAddr {
  ip : IpAddr,
  port : U16,
} deriving (Eq, Ord, Hashable)

{- | The socket address written in `s`, or `None`.

   The form is `a.b.c.d:port` for an IPv4 address and `[ipv6]:port` for an
   IPv6 one, with the address read by `net.ip_addr.parse`. The port is
   decimal, from `0` to `65535`, with no sign and no leading zero. Refused:
   an IPv6 address without brackets, an IPv4 address in brackets, and a
   missing or empty port.

   > map display (parse "[::1]:8080")
   Some "[::1]:8080"
   > parse "::1:8080"
   None -}
export
parse : String -> Option SocketAddr
parse s = match stripPrefix "[" s
  Some rest => do
    (host, portText) <- splitOnce "]:" rest
    addressOf V6 host portText
  None => do
    (host, portText) <- splitOnce ":" s
    addressOf V4 host portText

addressOf : Family -> String -> String -> Option SocketAddr
addressOf want host portText = match (IpAddr.parse host, portOf portText)
  (Some ip, Some port) if family ip == want =>
    Some SocketAddr { ip = ip, port = port }
  _ => None

-- Comparing with the canonical rendering refuses a sign, a leading zero and
-- surrounding space, whatever `Int.parse` accepts.
portOf : String -> Option U16
portOf t = match Int.parse t
  Some n if display n == t => U16.tryFromInt n
  _ => None

render : SocketAddr -> String
render sa = match family sa.ip
  V4 => "\{sa.ip}:\{sa.port}"
  V6 => "[\{sa.ip}]:\{sa.port}"

-- # Instances

export impl Display SocketAddr where
  display sa = render sa

export impl Debug SocketAddr where
  debug sa = "SocketAddr \{render sa}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("net" "ip_addr") ((mem "Family" true) (mem "IpAddr" false) (mem "family" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false))))
(DUse false (UseAlias ("u16") "U16"))
(DData Public "SocketAddr" () ((variant "SocketAddr" (ConNamed (field "ip" (TyCon "IpAddr")) (field "port" (TyCon "U16"))))) ())
(DImpl true "Eq" ((TyCon "SocketAddr")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SocketAddr" ((rf "ip" (PVar "$der$a0")) (rf "port" (PVar "$der$a1"))) false) (PRec "SocketAddr" ((rf "ip" (PVar "$der$b0")) (rf "port" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "SocketAddr")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SocketAddr" ((rf "ip" (PVar "$der$a0")) (rf "port" (PVar "$der$a1"))) false) (PRec "SocketAddr" ((rf "ip" (PVar "$der$b0")) (rf "port" (PVar "$der$b1"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Hashable" ((TyCon "SocketAddr")) () ((im "hash" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SocketAddr" ((rf "ip" (PVar "$der$a0")) (rf "port" (PVar "$der$a1"))) false) () (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 0))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (EApp (EVar "$core.hash") (EVar "$der$a1"))))))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SocketAddr"))))
(DFunDef false "parse" ((PVar "s")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "["))) (EVar "s")) (arm (PCon "Some" (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "]:"))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "host") (PVar "portText")) () (EApp (EApp (EApp (EVar "addressOf") (EVar "V6")) (EVar "host")) (EVar "portText"))))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ":"))) (EVar "s"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "host") (PVar "portText")) () (EApp (EApp (EApp (EVar "addressOf") (EVar "V4")) (EVar "host")) (EVar "portText")))))))))
(DTypeSig false "addressOf" (TyFun (TyCon "Family") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SocketAddr"))))))
(DFunDef false "addressOf" ((PVar "want") (PVar "host") (PVar "portText")) (EMatch (ETuple (EApp (EVar "IpAddr.parse") (EVar "host")) (EApp (EVar "portOf") (EVar "portText"))) (arm (PTuple (PCon "Some" (PVar "ip")) (PCon "Some" (PVar "port"))) ((GBool (EBinOp "==" (EApp (EVar "family") (EVar "ip")) (EVar "want")))) (EApp (EVar "Some") (ERecordCreate "SocketAddr" ((fa "ip" (EVar "ip")) (fa "port" (EVar "port")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "portOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "U16"))))
(DFunDef false "portOf" ((PVar "t")) (EMatch (EApp (EVar "Int.parse") (EVar "t")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp "==" (EApp (EVar "display") (EVar "n")) (EVar "t")))) (EApp (EVar "U16.tryFromInt") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "render" (TyFun (TyCon "SocketAddr") (TyCon "String")))
(DFunDef false "render" ((PVar "sa")) (EMatch (EApp (EVar "family") (EFieldAccess (EVar "sa") "ip")) (arm (PCon "V4") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "ip"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "port"))) (ELit (LString "")))) (arm (PCon "V6") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "ip"))) (ELit (LString "]:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "port"))) (ELit (LString ""))))))
(DImpl true "Display" ((TyCon "SocketAddr")) () ((im "display" ((PVar "sa")) (EApp (EVar "render") (EVar "sa")))))
(DImpl true "Debug" ((TyCon "SocketAddr")) () ((im "debug" ((PVar "sa")) (EBinOp "++" (EBinOp "++" (ELit (LString "SocketAddr ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "sa")))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("net" "ip_addr") ((mem "Family" true) (mem "IpAddr" false) (mem "family" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false))))
(DUse false (UseAlias ("u16") "U16"))
(DData Public "SocketAddr" () ((variant "SocketAddr" (ConNamed (field "ip" (TyCon "IpAddr")) (field "port" (TyCon "U16"))))) ())
(DImpl true "Eq" ((TyCon "SocketAddr")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SocketAddr" ((rf "ip" (PVar "$der$a0")) (rf "port" (PVar "$der$a1"))) false) (PRec "SocketAddr" ((rf "ip" (PVar "$der$b0")) (rf "port" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "SocketAddr")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SocketAddr" ((rf "ip" (PVar "$der$a0")) (rf "port" (PVar "$der$a1"))) false) (PRec "SocketAddr" ((rf "ip" (PVar "$der$b0")) (rf "port" (PVar "$der$b1"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Hashable" ((TyCon "SocketAddr")) () ((im "hash" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SocketAddr" ((rf "ip" (PVar "$der$a0")) (rf "port" (PVar "$der$a1"))) false) () (EApp (EApp (EVar "$core.derivedHashStep") (EApp (EApp (EVar "$core.derivedHashStep") (ELit (LInt 0))) (EApp (EVar "$core.hash") (EVar "$der$a0")))) (EApp (EVar "$core.hash") (EVar "$der$a1"))))))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SocketAddr"))))
(DFunDef false "parse" ((PVar "s")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "["))) (EVar "s")) (arm (PCon "Some" (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "]:"))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "host") (PVar "portText")) () (EApp (EApp (EApp (EVar "addressOf") (EVar "V6")) (EVar "host")) (EVar "portText"))))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ":"))) (EVar "s"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "host") (PVar "portText")) () (EApp (EApp (EApp (EVar "addressOf") (EVar "V4")) (EVar "host")) (EVar "portText")))))))))
(DTypeSig false "addressOf" (TyFun (TyCon "Family") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SocketAddr"))))))
(DFunDef false "addressOf" ((PVar "want") (PVar "host") (PVar "portText")) (EMatch (ETuple (EApp (EVar "IpAddr.parse") (EVar "host")) (EApp (EVar "portOf") (EVar "portText"))) (arm (PTuple (PCon "Some" (PVar "ip")) (PCon "Some" (PVar "port"))) ((GBool (EBinOp "==" (EApp (EVar "family") (EVar "ip")) (EVar "want")))) (EApp (EVar "Some") (ERecordCreate "SocketAddr" ((fa "ip" (EVar "ip")) (fa "port" (EVar "port")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "portOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "U16"))))
(DFunDef false "portOf" ((PVar "t")) (EMatch (EApp (EVar "Int.parse") (EVar "t")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp "==" (EApp (EMethodRef "display") (EVar "n")) (EVar "t")))) (EApp (EVar "U16.tryFromInt") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "render" (TyFun (TyCon "SocketAddr") (TyCon "String")))
(DFunDef false "render" ((PVar "sa")) (EMatch (EApp (EVar "family") (EFieldAccess (EVar "sa") "ip")) (arm (PCon "V4") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "ip"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "port"))) (ELit (LString "")))) (arm (PCon "V6") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "ip"))) (ELit (LString "]:"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sa") "port"))) (ELit (LString ""))))))
(DImpl true "Display" ((TyCon "SocketAddr")) () ((im "display" ((PVar "sa")) (EApp (EVar "render") (EVar "sa")))))
(DImpl true "Debug" ((TyCon "SocketAddr")) () ((im "debug" ((PVar "sa")) (EBinOp "++" (EBinOp "++" (ELit (LString "SocketAddr ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "sa")))) (ELit (LString ""))))))
