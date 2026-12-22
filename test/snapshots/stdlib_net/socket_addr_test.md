# META
source_lines=124
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/net/socket_addr.mdk`.
--
-- The tables are written out by hand. The record is built and parsed
-- through the qualifier, the way a caller writes it, so a clash between the
-- constructor `SocketAddr` and the qualifier `SocketAddr.` shows up here.

import net.ip_addr.{IpAddr}
import net.socket_addr.{SocketAddr(..)}
import test.{expectAll, expectEach, expectEqual, expectNone}
import u8 as U8
import u16 as U16

at : IpAddr -> U16 -> SocketAddr
at ip port = SocketAddr { ip = ip, port = port }

-- The socket address of a valid address text and a port.
sock : String -> U16 -> SocketAddr
sock s port =
  at (optionOrPanic "a test row's address parses: \{s}" (IpAddr.parse s)) port

test "a record renders with brackets around IPv6 only" = expectAll [
  expectEqual
    "127.0.0.1:8080"
    (display SocketAddr { ip = IpAddr.loopbackV4, port = 8080 }),
  expectEqual "[::1]:8080" (display (at IpAddr.loopbackV6 8080)),
  expectEqual "[::ffff:1.2.3.4]:80" (display (sock "::ffff:1.2.3.4" 80)),
  expectEqual "0.0.0.0:0" (display (at IpAddr.unspecifiedV4 0)),
  expectEqual "[2001:db8::1]:65535" (display (sock "2001:db8::1" 65535)),
  expectEqual "SocketAddr [::1]:8080" (debug (at IpAddr.loopbackV6 8080)),
]

-- Each valid text and the record it reads as.
valid : List (String, SocketAddr)
valid = [
  ("1.2.3.4:80", at (IpAddr.v4 1 2 3 4) 80),
  ("[::1]:8080", at IpAddr.loopbackV6 8080),
  ("0.0.0.0:0", at IpAddr.unspecifiedV4 0),
  ("255.255.255.255:65535", sock "255.255.255.255" 65535),
  ("[2001:DB8::1]:443", sock "2001:db8::1" 443),
  ("[::ffff:10.0.0.1]:22", sock "::ffff:10.0.0.1" 22),
]

test "valid texts parse" =
  expectEach
    (map
      (row =>
        (fst row, expectEqual (Some (snd row)) (SocketAddr.parse (fst row))))
      valid)

test "a parsed text renders canonically" = expectAll [
  expectEqual
    (Some "[2001:db8::1]:443")
    (map display (SocketAddr.parse "[2001:DB8:0::1]:443")),
  expectEqual (Some "1.2.3.4:80") (map display (SocketAddr.parse "1.2.3.4:80")),
]

hostile : List String
hostile = [
  "::1:80",
  "[::1]",
  "[::1]:",
  "[::1]:65536",
  "[::1]:99999999999999999999",
  "1.2.3.4",
  "1.2.3.4:",
  "1.2.3.4:080",
  "1.2.3.4:00",
  "1.2.3.4:+80",
  "1.2.3.4:-80",
  "1.2.3.4: 80",
  "1.2.3.4:80 ",
  "1.2.3.4:80x",
  "1.2.3.4:80:90",
  "1.2.3.4:0x50",
  "1.2.3.4:８０",
  "[1.2.3.4]:80",
  "[fe80::1%eth0]:80",
  "[::1]:80]",
  "[::1]]:80",
  "[[::1]]:80",
  " [::1]:80",
  "[ ::1]:80",
  "010.0.0.1:80",
  "localhost:80",
  ":80",
  "",
]

test "hostile texts are refused" =
  expectEach (map (s => (s, expectNone (SocketAddr.parse s))) hostile)

test "socket addresses compare by address, then port" = expectAll [
  expectEqual Lt (compare (sock "1.2.3.4" 9999) (sock "1.2.3.5" 1)),
  expectEqual Lt (compare (sock "1.2.3.4" 1) (sock "1.2.3.4" 2)),
  expectEqual Lt (compare (sock "255.255.255.255" 65535) (sock "::" 0)),
  expectEqual (sock "::1" 80) (sock "0::1" 80),
  expectEqual (hash (sock "::1" 80)) (hash (sock "0:0::0:1" 80)),
]

-- Builds a socket address from generated numbers: IPv4 when `k` is even.
socketFrom : Int -> Int -> Int -> SocketAddr
socketFrom k a p =
  let ip =
    if isEven k then
      IpAddr.v4
        (U8.truncate a)
        (U8.truncate (a / 256))
        (U8.truncate (a / 65536))
        (U8.truncate k)
    else
      IpAddr.v6
        (U16.truncate a)
        0
        0
        (U16.truncate k)
        0
        0
        0
        (U16.truncate (a * 31))
  at ip (U16.truncate p)

prop "parse reads the rendering back" (k : Int) (a : Int) (p : Int) =
  let sa = socketFrom k a p
  SocketAddr.parse (display sa) == Some sa
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("net" "ip_addr") ((mem "IpAddr" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("net" "socket_addr") ((mem "SocketAddr" true))))
(DUse false (UseAlias ("net" "socket_addr") "SocketAddr"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DTypeSig false "at" (TyFun (TyCon "IpAddr") (TyFun (TyCon "U16") (TyCon "SocketAddr"))))
(DFunDef false "at" ((PVar "ip") (PVar "port")) (ERecordCreate "SocketAddr" ((fa "ip" (EVar "ip")) (fa "port" (EVar "port")))))
(DTypeSig false "sock" (TyFun (TyCon "String") (TyFun (TyCon "U16") (TyCon "SocketAddr"))))
(DFunDef false "sock" ((PVar "s") (PVar "port")) (EApp (EApp (EVar "at") (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's address parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "IpAddr.parse") (EVar "s")))) (EVar "port")))
(DTest false "a record renders with brackets around IPv6 only" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "127.0.0.1:8080"))) (EApp (EVar "display") (ERecordCreate "SocketAddr" ((fa "ip" (EVar "IpAddr.loopbackV4")) (fa "port" (ELit (LInt 8080))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[::1]:8080"))) (EApp (EVar "display") (EApp (EApp (EVar "at") (EVar "IpAddr.loopbackV6")) (ELit (LInt 8080))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[::ffff:1.2.3.4]:80"))) (EApp (EVar "display") (EApp (EApp (EVar "sock") (ELit (LString "::ffff:1.2.3.4"))) (ELit (LInt 80))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.0.0.0:0"))) (EApp (EVar "display") (EApp (EApp (EVar "at") (EVar "IpAddr.unspecifiedV4")) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[2001:db8::1]:65535"))) (EApp (EVar "display") (EApp (EApp (EVar "sock") (ELit (LString "2001:db8::1"))) (ELit (LInt 65535))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "SocketAddr [::1]:8080"))) (EApp (EVar "debug") (EApp (EApp (EVar "at") (EVar "IpAddr.loopbackV6")) (ELit (LInt 8080))))))))
(DTypeSig false "valid" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SocketAddr"))))
(DFunDef false "valid" () (EListLit (ETuple (ELit (LString "1.2.3.4:80")) (EApp (EApp (EVar "at") (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LInt 3))) (ELit (LInt 4)))) (ELit (LInt 80)))) (ETuple (ELit (LString "[::1]:8080")) (EApp (EApp (EVar "at") (EVar "IpAddr.loopbackV6")) (ELit (LInt 8080)))) (ETuple (ELit (LString "0.0.0.0:0")) (EApp (EApp (EVar "at") (EVar "IpAddr.unspecifiedV4")) (ELit (LInt 0)))) (ETuple (ELit (LString "255.255.255.255:65535")) (EApp (EApp (EVar "sock") (ELit (LString "255.255.255.255"))) (ELit (LInt 65535)))) (ETuple (ELit (LString "[2001:DB8::1]:443")) (EApp (EApp (EVar "sock") (ELit (LString "2001:db8::1"))) (ELit (LInt 443)))) (ETuple (ELit (LString "[::ffff:10.0.0.1]:22")) (EApp (EApp (EVar "sock") (ELit (LString "::ffff:10.0.0.1"))) (ELit (LInt 22))))))
(DTest false "valid texts parse" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row")))) (EApp (EVar "SocketAddr.parse") (EApp (EVar "fst") (EVar "row"))))))) (EVar "valid"))))
(DTest false "a parsed text renders canonically" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "[2001:db8::1]:443")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "SocketAddr.parse") (ELit (LString "[2001:DB8:0::1]:443"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "1.2.3.4:80")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "SocketAddr.parse") (ELit (LString "1.2.3.4:80"))))))))
(DTypeSig false "hostile" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostile" () (EListLit (ELit (LString "::1:80")) (ELit (LString "[::1]")) (ELit (LString "[::1]:")) (ELit (LString "[::1]:65536")) (ELit (LString "[::1]:99999999999999999999")) (ELit (LString "1.2.3.4")) (ELit (LString "1.2.3.4:")) (ELit (LString "1.2.3.4:080")) (ELit (LString "1.2.3.4:00")) (ELit (LString "1.2.3.4:+80")) (ELit (LString "1.2.3.4:-80")) (ELit (LString "1.2.3.4: 80")) (ELit (LString "1.2.3.4:80 ")) (ELit (LString "1.2.3.4:80x")) (ELit (LString "1.2.3.4:80:90")) (ELit (LString "1.2.3.4:0x50")) (ELit (LString "1.2.3.4:８０")) (ELit (LString "[1.2.3.4]:80")) (ELit (LString "[fe80::1%eth0]:80")) (ELit (LString "[::1]:80]")) (ELit (LString "[::1]]:80")) (ELit (LString "[[::1]]:80")) (ELit (LString " [::1]:80")) (ELit (LString "[ ::1]:80")) (ELit (LString "010.0.0.1:80")) (ELit (LString "localhost:80")) (ELit (LString ":80")) (ELit (LString ""))))
(DTest false "hostile texts are refused" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "expectNone") (EApp (EVar "SocketAddr.parse") (EVar "s")))))) (EVar "hostile"))))
(DTest false "socket addresses compare by address, then port" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.4"))) (ELit (LInt 9999)))) (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.5"))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.4"))) (ELit (LInt 1)))) (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.4"))) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "sock") (ELit (LString "255.255.255.255"))) (ELit (LInt 65535)))) (EApp (EApp (EVar "sock") (ELit (LString "::"))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "sock") (ELit (LString "::1"))) (ELit (LInt 80)))) (EApp (EApp (EVar "sock") (ELit (LString "0::1"))) (ELit (LInt 80)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EApp (EVar "sock") (ELit (LString "::1"))) (ELit (LInt 80))))) (EApp (EVar "hash") (EApp (EApp (EVar "sock") (ELit (LString "0:0::0:1"))) (ELit (LInt 80))))))))
(DTypeSig false "socketFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "SocketAddr")))))
(DFunDef false "socketFrom" ((PVar "k") (PVar "a") (PVar "p")) (EBlock (DoLet false false (PVar "ip") (EIf (EApp (EVar "isEven") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (EApp (EVar "U8.truncate") (EVar "a"))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 256))))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 65536))))) (EApp (EVar "U8.truncate") (EVar "k"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (EApp (EVar "U16.truncate") (EVar "a"))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EVar "k"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EBinOp "*" (EVar "a") (ELit (LInt 31))))))) (DoExpr (EApp (EApp (EVar "at") (EVar "ip")) (EApp (EVar "U16.truncate") (EVar "p"))))))
(DProp false "parse reads the rendering back" ((pp "k" (TyCon "Int")) (pp "a" (TyCon "Int")) (pp "p" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sa") (EApp (EApp (EApp (EVar "socketFrom") (EVar "k")) (EVar "a")) (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EVar "SocketAddr.parse") (EApp (EVar "display") (EVar "sa"))) (EApp (EVar "Some") (EVar "sa"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("net" "ip_addr") ((mem "IpAddr" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("net" "socket_addr") ((mem "SocketAddr" true))))
(DUse false (UseAlias ("net" "socket_addr") "SocketAddr"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DTypeSig false "at" (TyFun (TyCon "IpAddr") (TyFun (TyCon "U16") (TyCon "SocketAddr"))))
(DFunDef false "at" ((PVar "ip") (PVar "port")) (ERecordCreate "SocketAddr" ((fa "ip" (EVar "ip")) (fa "port" (EVar "port")))))
(DTypeSig false "sock" (TyFun (TyCon "String") (TyFun (TyCon "U16") (TyCon "SocketAddr"))))
(DFunDef false "sock" ((PVar "s") (PVar "port")) (EApp (EApp (EVar "at") (EApp (EApp (EVar "optionOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "a test row's address parses: ")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "")))) (EApp (EVar "IpAddr.parse") (EVar "s")))) (EVar "port")))
(DTest false "a record renders with brackets around IPv6 only" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "127.0.0.1:8080"))) (EApp (EMethodRef "display") (ERecordCreate "SocketAddr" ((fa "ip" (EVar "IpAddr.loopbackV4")) (fa "port" (ELit (LInt 8080))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[::1]:8080"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "at") (EVar "IpAddr.loopbackV6")) (ELit (LInt 8080))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[::ffff:1.2.3.4]:80"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "sock") (ELit (LString "::ffff:1.2.3.4"))) (ELit (LInt 80))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.0.0.0:0"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "at") (EVar "IpAddr.unspecifiedV4")) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[2001:db8::1]:65535"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "sock") (ELit (LString "2001:db8::1"))) (ELit (LInt 65535))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "SocketAddr [::1]:8080"))) (EApp (EMethodRef "debug") (EApp (EApp (EVar "at") (EVar "IpAddr.loopbackV6")) (ELit (LInt 8080))))))))
(DTypeSig false "valid" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SocketAddr"))))
(DFunDef false "valid" () (EListLit (ETuple (ELit (LString "1.2.3.4:80")) (EApp (EApp (EVar "at") (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LInt 3))) (ELit (LInt 4)))) (ELit (LInt 80)))) (ETuple (ELit (LString "[::1]:8080")) (EApp (EApp (EVar "at") (EVar "IpAddr.loopbackV6")) (ELit (LInt 8080)))) (ETuple (ELit (LString "0.0.0.0:0")) (EApp (EApp (EVar "at") (EVar "IpAddr.unspecifiedV4")) (ELit (LInt 0)))) (ETuple (ELit (LString "255.255.255.255:65535")) (EApp (EApp (EVar "sock") (ELit (LString "255.255.255.255"))) (ELit (LInt 65535)))) (ETuple (ELit (LString "[2001:DB8::1]:443")) (EApp (EApp (EVar "sock") (ELit (LString "2001:db8::1"))) (ELit (LInt 443)))) (ETuple (ELit (LString "[::ffff:10.0.0.1]:22")) (EApp (EApp (EVar "sock") (ELit (LString "::ffff:10.0.0.1"))) (ELit (LInt 22))))))
(DTest false "valid texts parse" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row")))) (EApp (EVar "SocketAddr.parse") (EApp (EVar "fst") (EVar "row"))))))) (EVar "valid"))))
(DTest false "a parsed text renders canonically" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "[2001:db8::1]:443")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "SocketAddr.parse") (ELit (LString "[2001:DB8:0::1]:443"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "1.2.3.4:80")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "SocketAddr.parse") (ELit (LString "1.2.3.4:80"))))))))
(DTypeSig false "hostile" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "hostile" () (EListLit (ELit (LString "::1:80")) (ELit (LString "[::1]")) (ELit (LString "[::1]:")) (ELit (LString "[::1]:65536")) (ELit (LString "[::1]:99999999999999999999")) (ELit (LString "1.2.3.4")) (ELit (LString "1.2.3.4:")) (ELit (LString "1.2.3.4:080")) (ELit (LString "1.2.3.4:00")) (ELit (LString "1.2.3.4:+80")) (ELit (LString "1.2.3.4:-80")) (ELit (LString "1.2.3.4: 80")) (ELit (LString "1.2.3.4:80 ")) (ELit (LString "1.2.3.4:80x")) (ELit (LString "1.2.3.4:80:90")) (ELit (LString "1.2.3.4:0x50")) (ELit (LString "1.2.3.4:８０")) (ELit (LString "[1.2.3.4]:80")) (ELit (LString "[fe80::1%eth0]:80")) (ELit (LString "[::1]:80]")) (ELit (LString "[::1]]:80")) (ELit (LString "[[::1]]:80")) (ELit (LString " [::1]:80")) (ELit (LString "[ ::1]:80")) (ELit (LString "010.0.0.1:80")) (ELit (LString "localhost:80")) (ELit (LString ":80")) (ELit (LString ""))))
(DTest false "hostile texts are refused" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "expectNone") (EApp (EVar "SocketAddr.parse") (EVar "s")))))) (EVar "hostile"))))
(DTest false "socket addresses compare by address, then port" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.4"))) (ELit (LInt 9999)))) (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.5"))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.4"))) (ELit (LInt 1)))) (EApp (EApp (EVar "sock") (ELit (LString "1.2.3.4"))) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EVar "sock") (ELit (LString "255.255.255.255"))) (ELit (LInt 65535)))) (EApp (EApp (EVar "sock") (ELit (LString "::"))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "sock") (ELit (LString "::1"))) (ELit (LInt 80)))) (EApp (EApp (EVar "sock") (ELit (LString "0::1"))) (ELit (LInt 80)))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EApp (EVar "sock") (ELit (LString "::1"))) (ELit (LInt 80))))) (EApp (EMethodRef "hash") (EApp (EApp (EVar "sock") (ELit (LString "0:0::0:1"))) (ELit (LInt 80))))))))
(DTypeSig false "socketFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "SocketAddr")))))
(DFunDef false "socketFrom" ((PVar "k") (PVar "a") (PVar "p")) (EBlock (DoLet false false (PVar "ip") (EIf (EApp (EVar "isEven") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "IpAddr.v4") (EApp (EVar "U8.truncate") (EVar "a"))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 256))))) (EApp (EVar "U8.truncate") (EBinOp "/" (EVar "a") (ELit (LInt 65536))))) (EApp (EVar "U8.truncate") (EVar "k"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "IpAddr.v6") (EApp (EVar "U16.truncate") (EVar "a"))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EVar "k"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "U16.truncate") (EBinOp "*" (EVar "a") (ELit (LInt 31))))))) (DoExpr (EApp (EApp (EVar "at") (EVar "ip")) (EApp (EVar "U16.truncate") (EVar "p"))))))
(DProp false "parse reads the rendering back" ((pp "k" (TyCon "Int")) (pp "a" (TyCon "Int")) (pp "p" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sa") (EApp (EApp (EApp (EVar "socketFrom") (EVar "k")) (EVar "a")) (EVar "p"))) (DoExpr (EBinOp "==" (EApp (EVar "SocketAddr.parse") (EApp (EMethodRef "display") (EVar "sa"))) (EApp (EVar "Some") (EVar "sa"))))))
