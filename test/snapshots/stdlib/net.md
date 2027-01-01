# META
source_lines=549
stages=DESUGAR,MARK
# SOURCE
{- | TCP connections and name resolution.

   `connect` opens a connection and `listen` and `accept` receive them.
   `Connection` and `Listener` are distinct handle types, so one cannot be
   passed where the other is expected. `sendAll` and `recvAll`
   loop until every byte is transferred, and `sendString`, `recvString`,
   `sendLine`, and `recvLine` work in UTF-8 text. `withConnection`,
   `withListener`, and `serve` close their handle when the body
   finishes, on the `Ok` and `Err` paths alike.

   Every operation returns `Result IoError a`. A failed `connect` or
   `listen` names the host and port it was given as the error's subject;
   a failed operation on a handle has no subject.

   A host is a name or an address. An IPv4 address is written as four
   decimal numbers with no leading zeros. The other spellings some systems
   accept, such as `127.1`, `010.0.0.1` and `2130706433`, are an error of
   kind `io_error.InvalidInput`: the system would read them as a different address
   from the one they seem to name.

   A `Net` bound such as `<Net "example.com">` holds when the program runs. A
   host outside it is an error of kind `io_error.NotCapable`, and is not looked
   up. The bound is of the name, not of the addresses it resolves to.

   Networking works only in a program built for the native backend: the
   interpreter does not bind the `net` primitives, and the WebAssembly
   backend rejects a program that imports this module. -}

-- Medaka has no RAII / "finally" / catchable panics: a bracket acquires,
-- runs the body, and closes unconditionally, then returns the body's
-- result.  Because a `Result`-returning body has no non-local exit (a panic
-- ends the process outright, reclaiming the socket for free), "run the body then
-- close" is airtight (NET-DESIGN.md §4).  This module is verified by a
-- compiled loopback fixture rather than doctests, which would run under the
-- interpreter (NET-DESIGN.md §7).

import bytes as B
import bytes.{Bytes, fromArrayAssumeByteDomain}
import io_error.{IoError, fromHostText, fromHostTextAt, toHostText}
import list.{drop, reverse, take}
import net.ip_addr.{IpAddr}
import vector.{Vector, last, new, pushInPlace, toArray, truncateInPlace}
import string.{contains, fromUtf8}
import time.duration.{Duration, micros, millis, nanos, toMillis}
import u8 as U8
import test.{expectAll, expectEqual}

-- # Handles

-- A handle is the runtime's own socket: nothing here or in `net_async` builds
-- one, so a handle is only ever at the authority the extern that opened it
-- was granted, and every operation on it is charged there.

{- | A connected TCP socket, from `connect` or `accept`, at the authority of
   the host it reaches. -}
export type Connection (h : Authority Net) = Socket h

-- | A listening TCP socket, from `listen`, at the authority of its address.
export type Listener (a : Authority Net) = ListenSocket a

-- | Which direction of a connection `shutdown` closes.
public export data Shutdown = ShutdownRead | ShutdownWrite | ShutdownBoth

-- # Clients

{- | A host and a port as one text, `host:port`.

   A host with a colon in it, an IPv6 address, goes in brackets so that
   its colons are not read as the port's.

   > joinHostPort "example.com" 443
   "example.com:443"
   > joinHostPort "::1" 8080
   "[::1]:8080" -}
export
joinHostPort : String -> Int -> String
joinHostPort host port =
  if contains ":" host then "[\{host}]:\{port}" else "\{host}:\{port}"

{- | The addresses a host name resolves to.

   `resolve "localhost"` gives the loopback addresses, such as `127.0.0.1`
   and `::1`, in an order the host's resolver chooses.

   ```medaka
   import net.{resolve}

   main = match resolve "example.com"
     Ok addresses => each println addresses
     Err e =>
       ePutStrLn "no address: \{e}"
       exit 1
   ``` -}
export
resolve : (host : String) -> <Net host> Result IoError (List IpAddr)
resolve host =
  flatMap (addressesOf host) (mapErr (fromHostTextAt host) (netResolve host))

-- The extern answers with the resolver's numeric text, which always parses;
-- a text that does not is reported rather than dropped.
addressesOf : String -> List String -> Result IoError (List IpAddr)
addressesOf host texts = match traverse IpAddr.parse texts
  Some ips => Ok ips
  None =>
    Err
      (fromHostTextAt
        host
        "the resolver answered \{debug texts}, which is not a list of IP addresses")

{- | A connection to `host` on `port`.

   The host name is resolved first. `withConnection` is the form that
   closes the connection for you.

   ```medaka
   import net as Net

   main = match Net.connect "localhost" 5432
     Ok conn =>
       println "the database answers"
       resultOrPanic "close" (Net.close conn)
     Err e =>
       ePutStrLn "the database is not reachable: \{e}"
       exit 1
   ``` -}
export
connect : (host : String) -> Int -> <Net host> Result IoError (Connection host)
connect host port =
  mapErr (fromHostTextAt (joinHostPort host port)) (netTcpConnect host port)

-- # Servers

{- | A listener bound to `addr` on `port`.

   Port `0` lets the system pick a free port; `listenPort` reports which. -}
export
listen : (addr : String) -> Int -> <Net addr> Result IoError (Listener addr)
listen addr port =
  mapErr (fromHostTextAt (joinHostPort addr port)) (netTcpListen addr port)

{- | The port a listener is bound to.

   ```medaka
   import net as Net

   main =
     Net.withListener "127.0.0.1" 0 (listener =>
         map
           (port => println "listening on port \{port}")
           (Net.listenPort listener))
       |> resultOrPanic "listen"
   ``` -}
export
listenPort : Listener a -> <Net a> Result IoError Int
listenPort lis = mapErr fromHostText (netListenPort lis)

{- | Waits for the next connection to a listener.

   The connection is at the listener's authority: it is reached through the
   address the listener was granted.

   ```medaka
   import net as Net

   -- Answers one client and stops.
   main =
     Net.withListener "127.0.0.1" 7000 (listener => do
         conn <- Net.accept listener
         Net.sendLine conn "hello"
         Net.close conn)
       |> resultOrPanic "greeter"
   ``` -}
export
accept : Listener a -> <Net a> Result IoError (Connection a)
accept lis = mapErr fromHostText (netTcpAccept lis)

-- # Transfer

{- | Sends bytes in one call. The result is the number of bytes written,
   which may be fewer than given.

   `sendAll` is the form that sends everything. -}
export
send : Connection h -> Bytes -> <Net h> Result IoError Int
send conn bs =
  mapErr
    fromHostText
    (netSendBytesFrom conn (B.lendByteBlockUnsafe bs) 0 (B.length bs))

{- | Receives up to `n` bytes in one call.

   An empty result means the peer has closed the connection, unless `n` is
   zero: that asks for nothing, and the answer is empty at once. A negative
   `n` is an error. `recvAll` is the form that reads to the end.

   ```medaka
   import bytes as B
   import net as Net
   import net.{Connection}
   import io_error.{IoError}

   -- Sends everything back, until the client closes the connection.
   echo : Connection h -> <Net h> Result IoError Unit
   echo conn = do
     piece <- Net.recv conn 4096
     if B.isEmpty piece then
       Ok ()
     else do
       Net.sendAll conn piece
       echo conn
   ``` -}
export
recv : Connection h -> Int -> <Net h> Result IoError Bytes
recv conn n =
  map fromArrayAssumeByteDomain (mapErr fromHostText (netRecv conn n))

{- | Sends every byte, looping over `send` as needed.

   `Err` on the first failed send, or when a send writes nothing, which is
   treated as a stalled connection. -}
export
sendAll : Connection h -> Bytes -> <Net h> Result IoError Unit
sendAll conn bs =
  let bb = B.lendByteBlockUnsafe bs
  let end = B.length bs
  sendAllFrom
    (off => mapErr fromHostText (netSendBytesFrom conn bb off end))
    end
    0

-- The loop advances an offset through the payload's own block, and the
-- extern sends at most 64 KiB per call, so a large payload costs its own
-- length, not its length squared.
-- A send that writes nothing would repeat forever, so it is a failure.
stalledError : IoError
stalledError =
  fromHostText "EIO: net.sendAll: 0 bytes written (connection stalled)"

sendAllFrom : (Int -> <e> Result IoError Int) ->
  Int ->
  Int ->
  <e> Result IoError Unit
sendAllFrom write end off0 = go off0
  where
    go off =
      if off >= end then
        Ok ()
      else match write off
        Err e => Err e
        Ok 0 => Err stalledError
        Ok n => go (off + n)

testScriptedSend : Ref Int ->
  Ref (List Int) ->
  Ref (List Int) ->
  List Int ->
  Int ->
  Result IoError Int
testScriptedSend calls offsets sent payload off =
  let call = !calls
  calls := call + 1
  offsets := !offsets ++ [off]
  if call >= 3 then
    Err (fromHostText "unexpected fourth send")
  else
    let n =
      if call == 0 then 2 else if call == 1 then 3 else length payload - off
    sent := !sent ++ take n (drop off payload)
    Ok n

test "sendAll advances one offset and covers exact bytes" =
  let calls = Ref 0
  let offsets = Ref []
  let sent = Ref []
  let payload = [10, 20, 30, 40, 50, 60, 70, 80]
  let result = sendAllFrom (testScriptedSend calls offsets sent payload) 8 0
  expectAll [
    expectEqual (Ok ()) result,
    expectEqual 3 !calls,
    expectEqual [0, 2, 5] !offsets,
    expectEqual payload !sent,
  ]

test "sendAll rejects a zero-byte write exactly" =
  expectEqual
    (Err "EIO: net.sendAll: 0 bytes written (connection stalled)")
    (mapErr toHostText (sendAllFrom (_ => Ok 0) 1 0))

testFirstErrorSend : Ref Int -> Ref (List Int) -> Int -> Result IoError Int
testFirstErrorSend calls offsets off =
  let call = !calls
  calls := call + 1
  offsets := !offsets ++ [off]
  if call == 0 then
    Ok 2
  else if call == 1 then
    Err (fromHostText "boom")
  else
    Err (fromHostText "late call")

test "sendAll returns the first host error without another write" =
  let calls = Ref 0
  let offsets = Ref []
  let result = sendAllFrom (testFirstErrorSend calls offsets) 4 0
  expectAll [
    expectEqual (Err (fromHostText "boom")) result,
    expectEqual 2 !calls,
    expectEqual [0, 2] !offsets,
  ]

recvAllLoop : Connection h -> List Bytes -> <Net h> Result IoError Bytes
recvAllLoop conn chunks = match recv conn 4096
  Err e => Err e
  Ok chunk =>
    if B.isEmpty chunk then
      Ok (B.concat (reverse chunks))
    else
      recvAllLoop conn (chunk :: chunks)

{- | Receives everything until the peer closes the connection.

   `Err` on the first failed receive; whatever was read before it is
   discarded. -}
export
recvAll : Connection h -> <Net h> Result IoError Bytes
recvAll conn = recvAllLoop conn []

-- # Text

-- | Sends a string as UTF-8, every byte of it.
export
sendString : Connection h -> String -> <Net h> Result IoError Unit
sendString conn s = sendAll conn (B.encodeUtf8 s)

{- | Receives everything until the peer closes the connection, decoded as
   UTF-8.

   For a connection that stays open, read a line at a time with `recvLine`
   or a bounded amount with `recv`. -}
export
recvString : Connection h -> <Net h> Result IoError String
recvString conn = map (bs => fromUtf8 (B.toArray bs)) (recvAll conn)

-- | Sends a string as UTF-8 followed by a newline.
export
sendLine : Connection h -> String -> <Net h> Result IoError Unit
sendLine conn s = sendString conn (s ++ "\n")

recvLineLoop : Connection h ->
  Vector Int ->
  <Net h> Result IoError (Option String)
recvLineLoop conn buf = go ()
  where
    go () = match recv conn 1
      Err e => Err e
      Ok chunk =>
        if B.isEmpty chunk then
          -- EOF: no trailing newline seen. Report whatever was buffered, if any.
          if isEmpty buf then Ok None else Ok (Some (fromUtf8 (toArray buf)))
        else
          let b = U8.toInt chunk[0]
          if b == 10 then
            if last buf == Some 13 then truncateInPlace (length buf - 1) buf
            Ok (Some (fromUtf8 (toArray buf)))
          else
            pushInPlace b buf
            go ()

{- | Receives one line, without its line end, `\n` or `\r\n`.

   `None` when the peer has closed the connection and nothing was pending.
   A final line with no newline is still returned. Reads one byte per call,
   so it suits small line-based messages, not bulk transfer.

   ```medaka
   import io_error.{IoError}
   import net as Net

   -- Sends one command to a line-based server and reads one line back.
   ask : (host : String) ->
     Int ->
     String ->
     <Net host> Result IoError (Option String)
   ask host port command = Net.withConnection host port (conn => do
     Net.sendLine conn command
     Net.recvLine conn)
   ``` -}
export
recvLine : Connection h -> <Net h> Result IoError (Option String)
recvLine conn = recvLineLoop conn (new ())

-- # Lifecycle

{- | Shuts down one or both directions of a connection without closing it.

   Shutting down the sending side tells the peer that the request is complete,
   and leaves this side able to read the answer:

   ```medaka
   import io_error.{IoError}
   import net as Net
   import net.{Connection, Shutdown(..)}

   request : Connection h -> String -> <Net h> Result IoError String
   request conn text = do
     Net.sendString conn text
     Net.shutdown conn ShutdownWrite
     Net.recvString conn
   ``` -}
export
shutdown : Connection h -> Shutdown -> <Net h> Result IoError Unit
shutdown conn how = mapErr fromHostText (netShutdown conn (shutdownCode how))

shutdownCode : Shutdown -> Int
shutdownCode ShutdownRead = 0
shutdownCode ShutdownWrite = 1
shutdownCode ShutdownBoth = 2

{- | Closes a connection.

   Closing twice is not an error. Every other operation on a closed
   connection is one, of kind `io_error.Closed`. `withConnection` closes for
   you. -}
export
close : Connection h -> <Net h> Result IoError Unit
close conn = mapErr fromHostText (netClose conn)

-- | Closes a listener. Closing twice is not an error; every other operation
-- on a closed listener is one, of kind `io_error.Closed`.
export
closeListener : Listener a -> <Net a> Result IoError Unit
closeListener lis = mapErr fromHostText (netCloseListener lis)

{- | Sets a connection's send and receive timeout.

   A send or a receive that has waited this long is an error of kind
   `io_error.TimedOut`. A zero duration means no timeout, a negative one is an
   error, and any other is rounded up to a whole millisecond. Set one on any
   long-lived connection so a stalled peer cannot block forever.

   ```medaka
   import io_error.{IoError}
   import net as Net
   import time.duration.{seconds}

   -- The first line a server sends. Gives up once the server has sent nothing
   -- for five seconds.
   banner : (host : String) -> Int -> <Net host> Result IoError (Option String)
   banner host port = Net.withConnection host port (conn => do
     Net.setTimeout conn (seconds 5)
     Net.recvLine conn)
   ``` -}
export
setTimeout : Connection h -> Duration -> <Net h> Result IoError Unit
setTimeout conn d = mapErr fromHostText (netSetTimeout conn (timeoutMillis d))

-- [d] in milliseconds, away from zero: cut the other way, the shortest limits
-- would be the 0 that means none.
timeoutMillis : Duration -> Int
timeoutMillis d =
  let whole = toMillis d
  if millis whole == d then
    whole
  else if d < millis 0 then
    whole - 1
  else
    whole + 1

test "a timeout is rounded away from the zero that means none" =
  expectEqual
    [0, 1, 2, 5, 0 - 1, 0 - 2]
    (map timeoutMillis [
      nanos 0,
      nanos 1,
      micros 1500,
      millis 5,
      nanos (0 - 1),
      micros (0 - 1500),
    ])

{- | Connects to `host` on `port`, runs `body` on the connection, and closes
   it whatever `body` returns.

   The result is `body`'s result, or the connection error when connecting
   fails, in which case `body` does not run.

   `withConnection "127.0.0.1" 9000 (conn => sendString conn "hi")` -}
export
withConnection : (host : String) ->
  Int ->
  (Connection host -> <Net host | e> Result IoError a) ->
  <Net host | e> Result IoError a
withConnection host port body = do
  conn <- connect host port
  let r = body conn
  let _ =
    bestEffort
      "the connection is being torn down and `body`'s result is what the caller needs; a failed close has no recovery"
      (close conn)
  r

{- | Listens on `addr` and `port`, runs `body` on the listener, and closes
   it whatever `body` returns.

   The result is `body`'s result, or the error when listening fails. -}
export
withListener : (addr : String) ->
  Int ->
  (Listener addr -> <Net addr | e> Result IoError a) ->
  <Net addr | e> Result IoError a
withListener addr port body = do
  lis <- listen addr port
  let r = body lis
  let _ =
    bestEffort
      "the listener is being torn down and `body`'s result is what the caller needs; a failed close has no recovery"
      (closeListener lis)
  r

{- | Accepts connections forever, running `handle` on each and closing it
   afterwards.

   A failure in `handle` closes that connection and the loop continues. A
   failure in `accept` ends the loop with the error. Pair it with
   `withListener` to close the listener when the loop ends.

   ```medaka
   import net as Net

   main =
     Net.withListener "127.0.0.1" 7000 (listener => Net.serve listener (conn => do
         name <- Net.recvLine conn
         Net.sendLine conn "hello, \{optionOr "stranger" name}"))
       |> resultOrPanic "greeter"
   ``` -}
export
serve : Listener a ->
  (Connection a -> <Net a | e> Result IoError Unit) ->
  <Net a | e> Result IoError Unit
serve lis handle = go ()
  where
    go () = match accept lis
      Err e => Err e
      Ok conn =>
        let _ = handle conn
        bestEffort
          "the connection is finished whether or not `handle` succeeded and the loop must go on to the next one; a failed close has no recovery"
          (close conn)
        go ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false) (mem "fromHostTextAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("net" "ip_addr") ((mem "IpAddr" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("vector") ((mem "Vector" false) (mem "last" false) (mem "new" false) (mem "pushInPlace" false) (mem "toArray" false) (mem "truncateInPlace" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "fromUtf8" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "micros" false) (mem "millis" false) (mem "nanos" false) (mem "toMillis" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeAlias true "Connection" ("h") (TyApp (TyCon "Socket") (TyVar "h")))
(DTypeAlias true "Listener" ("a") (TyApp (TyCon "ListenSocket") (TyVar "a")))
(DData Public "Shutdown" () ((variant "ShutdownRead" (ConPos)) (variant "ShutdownWrite" (ConPos)) (variant "ShutdownBoth" (ConPos))) ())
(DTypeSig true "joinHostPort" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "joinHostPort" ((PVar "host") (PVar "port")) (EIf (EApp (EApp (EVar "contains") (ELit (LString ":"))) (EVar "host")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "host"))) (ELit (LString "]:"))) (EApp (EVar "$core.display") (EVar "port"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "host"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "port"))) (ELit (LString "")))))
(DTypeSig true "resolve" (TyFun (TyNamed "host" (TyCon "String")) (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "IpAddr"))))))
(DFunDef false "resolve" ((PVar "host")) (EApp (EApp (EVar "flatMap") (EApp (EVar "addressesOf") (EVar "host"))) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "host"))) (EApp (EVar "netResolve") (EVar "host")))))
(DTypeSig false "addressesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "IpAddr"))))))
(DFunDef false "addressesOf" ((PVar "host") (PVar "texts")) (EMatch (EApp (EApp (EVar "traverse") (EVar "IpAddr.parse")) (EVar "texts")) (arm (PCon "Some" (PVar "ips")) () (EApp (EVar "Ok") (EVar "ips"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "host")) (EBinOp "++" (EBinOp "++" (ELit (LString "the resolver answered ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "texts")))) (ELit (LString ", which is not a list of IP addresses"))))))))
(DTypeSig true "connect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host")))))))
(DFunDef false "connect" ((PVar "host") (PVar "port")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EApp (EApp (EVar "joinHostPort") (EVar "host")) (EVar "port")))) (EApp (EApp (EVar "netTcpConnect") (EVar "host")) (EVar "port"))))
(DTypeSig true "listen" (TyFun (TyNamed "addr" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "addr"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Listener") (TyVar "addr")))))))
(DFunDef false "listen" ((PVar "addr") (PVar "port")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EApp (EApp (EVar "joinHostPort") (EVar "addr")) (EVar "port")))) (EApp (EApp (EVar "netTcpListen") (EVar "addr")) (EVar "port"))))
(DTypeSig true "listenPort" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "listenPort" ((PVar "lis")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netListenPort") (EVar "lis"))))
(DTypeSig true "accept" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a"))))))
(DFunDef false "accept" ((PVar "lis")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netTcpAccept") (EVar "lis"))))
(DTypeSig true "send" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "send" ((PVar "conn") (PVar "bs")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EApp (EApp (EVar "netSendBytesFrom") (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bs"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bs")))))
(DTypeSig true "recv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))
(DFunDef false "recv" ((PVar "conn") (PVar "n")) (EApp (EApp (EVar "map") (EVar "fromArrayAssumeByteDomain")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EVar "netRecv") (EVar "conn")) (EVar "n")))))
(DTypeSig true "sendAll" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendAll" ((PVar "conn") (PVar "bs")) (EBlock (DoLet false false (PVar "bb") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bs"))) (DoLet false false (PVar "end") (EApp (EVar "B.length") (EVar "bs"))) (DoExpr (EApp (EApp (EApp (EVar "sendAllFrom") (ELam ((PVar "off")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EApp (EApp (EVar "netSendBytesFrom") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (EVar "end")) (ELit (LInt 0))))))
(DTypeSig false "stalledError" (TyCon "IoError"))
(DFunDef false "stalledError" () (EApp (EVar "fromHostText") (ELit (LString "EIO: net.sendAll: 0 bytes written (connection stalled)"))))
(DTypeSig false "sendAllFrom" (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "sendAllFrom" ((PVar "write") (PVar "end") (PVar "off0")) (ELetGroup ((lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "end")) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "write") (EVar "off")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PLit (LInt 0))) () (EApp (EVar "Err") (EVar "stalledError"))) (arm (PCon "Ok" (PVar "n")) () (EApp (EVar "go") (EBinOp "+" (EVar "off") (EVar "n"))))))))) (EApp (EVar "go") (EVar "off0"))))
(DTypeSig false "testScriptedSend" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))))
(DFunDef false "testScriptedSend" ((PVar "calls") (PVar "offsets") (PVar "sent") (PVar "payload") (PVar "off")) (EBlock (DoLet false false (PVar "call") (EUnOp "!" (EVar "calls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EVar "call") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "offsets")) (EBinOp "++" (EUnOp "!" (EVar "offsets")) (EListLit (EVar "off"))))) (DoExpr (EIf (EBinOp ">=" (EVar "call") (ELit (LInt 3))) (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "unexpected fourth send")))) (EBlock (DoLet false false (PVar "n") (EIf (EBinOp "==" (EVar "call") (ELit (LInt 0))) (ELit (LInt 2)) (EIf (EBinOp "==" (EVar "call") (ELit (LInt 1))) (ELit (LInt 3)) (EBinOp "-" (EApp (EVar "length") (EVar "payload")) (EVar "off"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sent")) (EBinOp "++" (EUnOp "!" (EVar "sent")) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EApp (EVar "drop") (EVar "off")) (EVar "payload")))))) (DoExpr (EApp (EVar "Ok") (EVar "n"))))))))
(DTest false "sendAll advances one offset and covers exact bytes" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "offsets") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "sent") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "payload") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)) (ELit (LInt 40)) (ELit (LInt 50)) (ELit (LInt 60)) (ELit (LInt 70)) (ELit (LInt 80)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "sendAllFrom") (EApp (EApp (EApp (EApp (EVar "testScriptedSend") (EVar "calls")) (EVar "offsets")) (EVar "sent")) (EVar "payload"))) (ELit (LInt 8))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 5)))) (EUnOp "!" (EVar "offsets"))) (EApp (EApp (EVar "expectEqual") (EVar "payload")) (EUnOp "!" (EVar "sent"))))))))
(DTest false "sendAll rejects a zero-byte write exactly" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EIO: net.sendAll: 0 bytes written (connection stalled)")))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EApp (EVar "sendAllFrom") (ELam (PWild) (EApp (EVar "Ok") (ELit (LInt 0))))) (ELit (LInt 1))) (ELit (LInt 0))))))
(DTypeSig false "testFirstErrorSend" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "testFirstErrorSend" ((PVar "calls") (PVar "offsets") (PVar "off")) (EBlock (DoLet false false (PVar "call") (EUnOp "!" (EVar "calls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EVar "call") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "offsets")) (EBinOp "++" (EUnOp "!" (EVar "offsets")) (EListLit (EVar "off"))))) (DoExpr (EIf (EBinOp "==" (EVar "call") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 2))) (EIf (EBinOp "==" (EVar "call") (ELit (LInt 1))) (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "boom")))) (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "late call")))))))))
(DTest false "sendAll returns the first host error without another write" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "offsets") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "sendAllFrom") (EApp (EApp (EVar "testFirstErrorSend") (EVar "calls")) (EVar "offsets"))) (ELit (LInt 4))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "boom"))))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EUnOp "!" (EVar "calls"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 2)))) (EUnOp "!" (EVar "offsets"))))))))
(DTypeSig false "recvAllLoop" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))
(DFunDef false "recvAllLoop" ((PVar "conn") (PVar "chunks")) (EMatch (EApp (EApp (EVar "recv") (EVar "conn")) (ELit (LInt 4096))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "chunk")) () (EIf (EApp (EVar "B.isEmpty") (EVar "chunk")) (EApp (EVar "Ok") (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "chunks")))) (EApp (EApp (EVar "recvAllLoop") (EVar "conn")) (EBinOp "::" (EVar "chunk") (EVar "chunks")))))))
(DTypeSig true "recvAll" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))
(DFunDef false "recvAll" ((PVar "conn")) (EApp (EApp (EVar "recvAllLoop") (EVar "conn")) (EListLit)))
(DTypeSig true "sendString" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "String") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendString" ((PVar "conn") (PVar "s")) (EApp (EApp (EVar "sendAll") (EVar "conn")) (EApp (EVar "B.encodeUtf8") (EVar "s"))))
(DTypeSig true "recvString" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "recvString" ((PVar "conn")) (EApp (EApp (EVar "map") (ELam ((PVar "bs")) (EApp (EVar "fromUtf8") (EApp (EVar "B.toArray") (EVar "bs"))))) (EApp (EVar "recvAll") (EVar "conn"))))
(DTypeSig true "sendLine" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "String") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendLine" ((PVar "conn") (PVar "s")) (EApp (EApp (EVar "sendString") (EVar "conn")) (EBinOp "++" (EVar "s") (ELit (LString "\n")))))
(DTypeSig false "recvLineLoop" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyCon "Vector") (TyCon "Int")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "recvLineLoop" ((PVar "conn") (PVar "buf")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EApp (EVar "recv") (EVar "conn")) (ELit (LInt 1))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "chunk")) () (EIf (EApp (EVar "B.isEmpty") (EVar "chunk")) (EIf (EApp (EVar "isEmpty") (EVar "buf")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "buf")))))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "chunk")) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp "==" (EVar "b") (ELit (LInt 10))) (EBlock (DoExpr (EIf (EBinOp "==" (EApp (EVar "last") (EVar "buf")) (EApp (EVar "Some") (ELit (LInt 13)))) (EApp (EApp (EVar "truncateInPlace") (EBinOp "-" (EApp (EVar "length") (EVar "buf")) (ELit (LInt 1)))) (EVar "buf")) (ELit LUnit))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "buf"))))))) (EBlock (DoExpr (EApp (EApp (EVar "pushInPlace") (EVar "b")) (EVar "buf"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "recvLine" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recvLine" ((PVar "conn")) (EApp (EApp (EVar "recvLineLoop") (EVar "conn")) (EApp (EVar "new") (ELit LUnit))))
(DTypeSig true "shutdown" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Shutdown") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "shutdown" ((PVar "conn") (PVar "how")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EVar "netShutdown") (EVar "conn")) (EApp (EVar "shutdownCode") (EVar "how")))))
(DTypeSig false "shutdownCode" (TyFun (TyCon "Shutdown") (TyCon "Int")))
(DFunDef false "shutdownCode" ((PCon "ShutdownRead")) (ELit (LInt 0)))
(DFunDef false "shutdownCode" ((PCon "ShutdownWrite")) (ELit (LInt 1)))
(DFunDef false "shutdownCode" ((PCon "ShutdownBoth")) (ELit (LInt 2)))
(DTypeSig true "close" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "close" ((PVar "conn")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netClose") (EVar "conn"))))
(DTypeSig true "closeListener" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "closeListener" ((PVar "lis")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netCloseListener") (EVar "lis"))))
(DTypeSig true "setTimeout" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Duration") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "setTimeout" ((PVar "conn") (PVar "d")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EVar "netSetTimeout") (EVar "conn")) (EApp (EVar "timeoutMillis") (EVar "d")))))
(DTypeSig false "timeoutMillis" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "timeoutMillis" ((PVar "d")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "toMillis") (EVar "d"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "millis") (EVar "whole")) (EVar "d")) (EVar "whole") (EIf (EBinOp "<" (EVar "d") (EApp (EVar "millis") (ELit (LInt 0)))) (EBinOp "-" (EVar "whole") (ELit (LInt 1))) (EBinOp "+" (EVar "whole") (ELit (LInt 1))))))))
(DTest false "a timeout is rounded away from the zero that means none" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5)) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2))))) (EApp (EApp (EVar "map") (EVar "timeoutMillis")) (EListLit (EApp (EVar "nanos") (ELit (LInt 0))) (EApp (EVar "nanos") (ELit (LInt 1))) (EApp (EVar "micros") (ELit (LInt 1500))) (EApp (EVar "millis") (ELit (LInt 5))) (EApp (EVar "nanos") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "micros") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1500))))))))
(DTypeSig true "withConnection" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "host")) (TyEffect ((atom "Net" (name "host"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyEffect ((atom "Net" (name "host"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))))))
(DFunDef false "withConnection" ((PVar "host") (PVar "port") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "connect") (EVar "host")) (EVar "port"))) (ELam ((PVar "conn")) (ELet false (PVar "r") (EApp (EVar "body") (EVar "conn")) (ELet false PWild (EApp (EApp (EVar "bestEffort") (ELit (LString "the connection is being torn down and `body`'s result is what the caller needs; a failed close has no recovery"))) (EApp (EVar "close") (EVar "conn"))) (EVar "r"))))))
(DTypeSig true "withListener" (TyFun (TyNamed "addr" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyFun (TyApp (TyCon "Listener") (TyVar "addr")) (TyEffect ((atom "Net" (name "addr"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyEffect ((atom "Net" (name "addr"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))))))
(DFunDef false "withListener" ((PVar "addr") (PVar "port") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "listen") (EVar "addr")) (EVar "port"))) (ELam ((PVar "lis")) (ELet false (PVar "r") (EApp (EVar "body") (EVar "lis")) (ELet false PWild (EApp (EApp (EVar "bestEffort") (ELit (LString "the listener is being torn down and `body`'s result is what the caller needs; a failed close has no recovery"))) (EApp (EVar "closeListener") (EVar "lis"))) (EVar "r"))))))
(DTypeSig true "serve" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyEffect ((atom "Net" (name "a"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "serve" ((PVar "lis") (PVar "handle")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EVar "accept") (EVar "lis")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "conn")) () (EBlock (DoLet false false PWild (EApp (EVar "handle") (EVar "conn"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the connection is finished whether or not `handle` succeeded and the loop must go on to the next one; a failed close has no recovery"))) (EApp (EVar "close") (EVar "conn")))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))) (EApp (EVar "go") (ELit LUnit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false) (mem "fromHostTextAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("net" "ip_addr") ((mem "IpAddr" false))))
(DUse false (UseAlias ("net" "ip_addr") "IpAddr"))
(DUse false (UseGroup ("vector") ((mem "Vector" false) (mem "last" false) (mem "new" false) (mem "pushInPlace" false) (mem "toArray" false) (mem "truncateInPlace" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "fromUtf8" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "micros" false) (mem "millis" false) (mem "nanos" false) (mem "toMillis" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeAlias true "Connection" ("h") (TyApp (TyCon "Socket") (TyVar "h")))
(DTypeAlias true "Listener" ("a") (TyApp (TyCon "ListenSocket") (TyVar "a")))
(DData Public "Shutdown" () ((variant "ShutdownRead" (ConPos)) (variant "ShutdownWrite" (ConPos)) (variant "ShutdownBoth" (ConPos))) ())
(DTypeSig true "joinHostPort" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "joinHostPort" ((PVar "host") (PVar "port")) (EIf (EApp (EApp (EVar "contains") (ELit (LString ":"))) (EVar "host")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "host"))) (ELit (LString "]:"))) (EApp (EVar "$core.display") (EVar "port"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "host"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "port"))) (ELit (LString "")))))
(DTypeSig true "resolve" (TyFun (TyNamed "host" (TyCon "String")) (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "IpAddr"))))))
(DFunDef false "resolve" ((PVar "host")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "addressesOf") (EVar "host"))) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "host"))) (EApp (EVar "netResolve") (EVar "host")))))
(DTypeSig false "addressesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "IpAddr"))))))
(DFunDef false "addressesOf" ((PVar "host") (PVar "texts")) (EMatch (EApp (EApp (EMethodRef "traverse") (EVar "IpAddr.parse")) (EVar "texts")) (arm (PCon "Some" (PVar "ips")) () (EApp (EVar "Ok") (EVar "ips"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "host")) (EBinOp "++" (EBinOp "++" (ELit (LString "the resolver answered ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "texts")))) (ELit (LString ", which is not a list of IP addresses"))))))))
(DTypeSig true "connect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host")))))))
(DFunDef false "connect" ((PVar "host") (PVar "port")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EApp (EApp (EVar "joinHostPort") (EVar "host")) (EVar "port")))) (EApp (EApp (EVar "netTcpConnect") (EVar "host")) (EVar "port"))))
(DTypeSig true "listen" (TyFun (TyNamed "addr" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "addr"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Listener") (TyVar "addr")))))))
(DFunDef false "listen" ((PVar "addr") (PVar "port")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EApp (EApp (EVar "joinHostPort") (EVar "addr")) (EVar "port")))) (EApp (EApp (EVar "netTcpListen") (EVar "addr")) (EVar "port"))))
(DTypeSig true "listenPort" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "listenPort" ((PVar "lis")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netListenPort") (EVar "lis"))))
(DTypeSig true "accept" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a"))))))
(DFunDef false "accept" ((PVar "lis")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netTcpAccept") (EVar "lis"))))
(DTypeSig true "send" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "send" ((PVar "conn") (PVar "bs")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EApp (EApp (EVar "netSendBytesFrom") (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bs"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bs")))))
(DTypeSig true "recv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))
(DFunDef false "recv" ((PVar "conn") (PVar "n")) (EApp (EApp (EMethodRef "map") (EVar "fromArrayAssumeByteDomain")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EVar "netRecv") (EVar "conn")) (EVar "n")))))
(DTypeSig true "sendAll" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendAll" ((PVar "conn") (PVar "bs")) (EBlock (DoLet false false (PVar "bb") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bs"))) (DoLet false false (PVar "end") (EApp (EVar "B.length") (EVar "bs"))) (DoExpr (EApp (EApp (EApp (EVar "sendAllFrom") (ELam ((PVar "off")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EApp (EApp (EVar "netSendBytesFrom") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (EVar "end")) (ELit (LInt 0))))))
(DTypeSig false "stalledError" (TyCon "IoError"))
(DFunDef false "stalledError" () (EApp (EVar "fromHostText") (ELit (LString "EIO: net.sendAll: 0 bytes written (connection stalled)"))))
(DTypeSig false "sendAllFrom" (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "sendAllFrom" ((PVar "write") (PVar "end") (PVar "off0")) (ELetGroup ((lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "end")) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "write") (EVar "off")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PLit (LInt 0))) () (EApp (EVar "Err") (EVar "stalledError"))) (arm (PCon "Ok" (PVar "n")) () (EApp (EVar "go") (EBinOp "+" (EVar "off") (EVar "n"))))))))) (EApp (EVar "go") (EVar "off0"))))
(DTypeSig false "testScriptedSend" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))))
(DFunDef false "testScriptedSend" ((PVar "calls") (PVar "offsets") (PVar "sent") (PVar "payload") (PVar "off")) (EBlock (DoLet false false (PVar "call") (EUnOp "!" (EVar "calls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EVar "call") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "offsets")) (EBinOp "++" (EUnOp "!" (EVar "offsets")) (EListLit (EVar "off"))))) (DoExpr (EIf (EBinOp ">=" (EVar "call") (ELit (LInt 3))) (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "unexpected fourth send")))) (EBlock (DoLet false false (PVar "n") (EIf (EBinOp "==" (EVar "call") (ELit (LInt 0))) (ELit (LInt 2)) (EIf (EBinOp "==" (EVar "call") (ELit (LInt 1))) (ELit (LInt 3)) (EBinOp "-" (EApp (EMethodRef "length") (EVar "payload")) (EVar "off"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sent")) (EBinOp "++" (EUnOp "!" (EVar "sent")) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EApp (EVar "drop") (EVar "off")) (EVar "payload")))))) (DoExpr (EApp (EVar "Ok") (EVar "n"))))))))
(DTest false "sendAll advances one offset and covers exact bytes" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "offsets") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "sent") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "payload") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)) (ELit (LInt 40)) (ELit (LInt 50)) (ELit (LInt 60)) (ELit (LInt 70)) (ELit (LInt 80)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "sendAllFrom") (EApp (EApp (EApp (EApp (EVar "testScriptedSend") (EVar "calls")) (EVar "offsets")) (EVar "sent")) (EVar "payload"))) (ELit (LInt 8))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 5)))) (EUnOp "!" (EVar "offsets"))) (EApp (EApp (EVar "expectEqual") (EVar "payload")) (EUnOp "!" (EVar "sent"))))))))
(DTest false "sendAll rejects a zero-byte write exactly" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EIO: net.sendAll: 0 bytes written (connection stalled)")))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EApp (EVar "sendAllFrom") (ELam (PWild) (EApp (EVar "Ok") (ELit (LInt 0))))) (ELit (LInt 1))) (ELit (LInt 0))))))
(DTypeSig false "testFirstErrorSend" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "testFirstErrorSend" ((PVar "calls") (PVar "offsets") (PVar "off")) (EBlock (DoLet false false (PVar "call") (EUnOp "!" (EVar "calls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EVar "call") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "offsets")) (EBinOp "++" (EUnOp "!" (EVar "offsets")) (EListLit (EVar "off"))))) (DoExpr (EIf (EBinOp "==" (EVar "call") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 2))) (EIf (EBinOp "==" (EVar "call") (ELit (LInt 1))) (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "boom")))) (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "late call")))))))))
(DTest false "sendAll returns the first host error without another write" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "offsets") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "sendAllFrom") (EApp (EApp (EVar "testFirstErrorSend") (EVar "calls")) (EVar "offsets"))) (ELit (LInt 4))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EVar "fromHostText") (ELit (LString "boom"))))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EUnOp "!" (EVar "calls"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 2)))) (EUnOp "!" (EVar "offsets"))))))))
(DTypeSig false "recvAllLoop" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))
(DFunDef false "recvAllLoop" ((PVar "conn") (PVar "chunks")) (EMatch (EApp (EApp (EVar "recv") (EVar "conn")) (ELit (LInt 4096))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "chunk")) () (EIf (EApp (EVar "B.isEmpty") (EVar "chunk")) (EApp (EVar "Ok") (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "chunks")))) (EApp (EApp (EVar "recvAllLoop") (EVar "conn")) (EBinOp "::" (EVar "chunk") (EVar "chunks")))))))
(DTypeSig true "recvAll" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))
(DFunDef false "recvAll" ((PVar "conn")) (EApp (EApp (EVar "recvAllLoop") (EVar "conn")) (EListLit)))
(DTypeSig true "sendString" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "String") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendString" ((PVar "conn") (PVar "s")) (EApp (EApp (EVar "sendAll") (EVar "conn")) (EApp (EVar "B.encodeUtf8") (EVar "s"))))
(DTypeSig true "recvString" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "recvString" ((PVar "conn")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "bs")) (EApp (EVar "fromUtf8") (EApp (EVar "B.toArray") (EVar "bs"))))) (EApp (EVar "recvAll") (EVar "conn"))))
(DTypeSig true "sendLine" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "String") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendLine" ((PVar "conn") (PVar "s")) (EApp (EApp (EVar "sendString") (EVar "conn")) (EBinOp "++" (EVar "s") (ELit (LString "\n")))))
(DTypeSig false "recvLineLoop" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyCon "Vector") (TyCon "Int")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "recvLineLoop" ((PVar "conn") (PVar "buf")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EApp (EVar "recv") (EVar "conn")) (ELit (LInt 1))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "chunk")) () (EIf (EApp (EVar "B.isEmpty") (EVar "chunk")) (EIf (EApp (EMethodRef "isEmpty") (EVar "buf")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "buf")))))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "chunk")) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp "==" (EVar "b") (ELit (LInt 10))) (EBlock (DoExpr (EIf (EBinOp "==" (EApp (EVar "last") (EVar "buf")) (EApp (EVar "Some") (ELit (LInt 13)))) (EApp (EApp (EVar "truncateInPlace") (EBinOp "-" (EApp (EMethodRef "length") (EVar "buf")) (ELit (LInt 1)))) (EVar "buf")) (ELit LUnit))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "fromUtf8") (EApp (EVar "toArray") (EVar "buf"))))))) (EBlock (DoExpr (EApp (EApp (EVar "pushInPlace") (EVar "b")) (EVar "buf"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "recvLine" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recvLine" ((PVar "conn")) (EApp (EApp (EVar "recvLineLoop") (EVar "conn")) (EApp (EVar "new") (ELit LUnit))))
(DTypeSig true "shutdown" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Shutdown") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "shutdown" ((PVar "conn") (PVar "how")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EVar "netShutdown") (EVar "conn")) (EApp (EVar "shutdownCode") (EVar "how")))))
(DTypeSig false "shutdownCode" (TyFun (TyCon "Shutdown") (TyCon "Int")))
(DFunDef false "shutdownCode" ((PCon "ShutdownRead")) (ELit (LInt 0)))
(DFunDef false "shutdownCode" ((PCon "ShutdownWrite")) (ELit (LInt 1)))
(DFunDef false "shutdownCode" ((PCon "ShutdownBoth")) (ELit (LInt 2)))
(DTypeSig true "close" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "close" ((PVar "conn")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netClose") (EVar "conn"))))
(DTypeSig true "closeListener" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "closeListener" ((PVar "lis")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "netCloseListener") (EVar "lis"))))
(DTypeSig true "setTimeout" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Duration") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "setTimeout" ((PVar "conn") (PVar "d")) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EApp (EVar "netSetTimeout") (EVar "conn")) (EApp (EVar "timeoutMillis") (EVar "d")))))
(DTypeSig false "timeoutMillis" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "timeoutMillis" ((PVar "d")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "toMillis") (EVar "d"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "millis") (EVar "whole")) (EVar "d")) (EVar "whole") (EIf (EBinOp "<" (EVar "d") (EApp (EVar "millis") (ELit (LInt 0)))) (EBinOp "-" (EVar "whole") (ELit (LInt 1))) (EBinOp "+" (EVar "whole") (ELit (LInt 1))))))))
(DTest false "a timeout is rounded away from the zero that means none" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5)) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2))))) (EApp (EApp (EMethodRef "map") (EVar "timeoutMillis")) (EListLit (EApp (EVar "nanos") (ELit (LInt 0))) (EApp (EVar "nanos") (ELit (LInt 1))) (EApp (EVar "micros") (ELit (LInt 1500))) (EApp (EVar "millis") (ELit (LInt 5))) (EApp (EVar "nanos") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "micros") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1500))))))))
(DTypeSig true "withConnection" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "host")) (TyEffect ((atom "Net" (name "host"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyEffect ((atom "Net" (name "host"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))))))
(DFunDef false "withConnection" ((PVar "host") (PVar "port") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "connect") (EVar "host")) (EVar "port"))) (ELam ((PVar "conn")) (ELet false (PVar "r") (EApp (EVar "body") (EVar "conn")) (ELet false PWild (EApp (EApp (EVar "bestEffort") (ELit (LString "the connection is being torn down and `body`'s result is what the caller needs; a failed close has no recovery"))) (EApp (EVar "close") (EVar "conn"))) (EVar "r"))))))
(DTypeSig true "withListener" (TyFun (TyNamed "addr" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyFun (TyApp (TyCon "Listener") (TyVar "addr")) (TyEffect ((atom "Net" (name "addr"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyEffect ((atom "Net" (name "addr"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))))))
(DFunDef false "withListener" ((PVar "addr") (PVar "port") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "listen") (EVar "addr")) (EVar "port"))) (ELam ((PVar "lis")) (ELet false (PVar "r") (EApp (EVar "body") (EVar "lis")) (ELet false PWild (EApp (EApp (EVar "bestEffort") (ELit (LString "the listener is being torn down and `body`'s result is what the caller needs; a failed close has no recovery"))) (EApp (EVar "closeListener") (EVar "lis"))) (EVar "r"))))))
(DTypeSig true "serve" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyEffect ((atom "Net" (name "a"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "serve" ((PVar "lis") (PVar "handle")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EVar "accept") (EVar "lis")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "conn")) () (EBlock (DoLet false false PWild (EApp (EVar "handle") (EVar "conn"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the connection is finished whether or not `handle` succeeded and the loop must go on to the next one; a failed close has no recovery"))) (EApp (EVar "close") (EVar "conn")))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))) (EApp (EVar "go") (ELit LUnit))))
