# META
source_lines=258
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/io_error.mdk`: the token table, the reading of a host's
-- `Err` text, and `display`.

import io_error.{
  IoError(..), Kind(..), fromHostText, fromHostTextAt, kindOf, new, newAt,
  toHostText
}
import test.{expectAll, expectEach, expectEqual, expectSatisfies}

-- # Tokens

-- Every token with a category of its own, beside that category.
categorized : List (String, Kind)
categorized = [
  ("ENOENT", NotFound),
  ("EACCES", PermissionDenied),
  ("EPERM", PermissionDenied),
  ("ENOTCAPABLE", NotCapable),
  ("EEXIST", AlreadyExists),
  ("ENOTDIR", NotADirectory),
  ("EISDIR", IsADirectory),
  ("ENOTEMPTY", DirectoryNotEmpty),
  ("EINVAL", InvalidInput),
  ("ENAMETOOLONG", InvalidInput),
  ("E2BIG", InvalidInput),
  ("EOVERFLOW", InvalidInput),
  ("EILSEQ", InvalidData),
  ("EBADF", Closed),
  ("ETIMEDOUT", TimedOut),
  ("EAGAIN", WouldBlock),
  ("EWOULDBLOCK", WouldBlock),
  ("EINPROGRESS", WouldBlock),
  ("EINTR", Interrupted),
  ("ECONNREFUSED", ConnectionRefused),
  ("ECONNRESET", ConnectionReset),
  ("ECONNABORTED", ConnectionAborted),
  ("ENOTCONN", NotConnected),
  ("EPIPE", BrokenPipe),
  ("EADDRINUSE", AddressInUse),
  ("EADDRNOTAVAIL", AddressNotAvailable),
  ("EAI_NONAME", HostNotFound),
  ("EAI_NODATA", HostNotFound),
  ("EHOSTUNREACH", HostUnreachable),
  ("EHOSTDOWN", HostUnreachable),
  ("ENETUNREACH", NetworkUnreachable),
  ("ENETDOWN", NetworkUnreachable),
  ("ENOSPC", StorageFull),
  ("EDQUOT", StorageFull),
  ("EROFS", ReadOnlyFilesystem),
  ("EXDEV", CrossesDevices),
  ("EBUSY", ResourceBusy),
  ("EMFILE", TooManyOpenFiles),
  ("ENFILE", TooManyOpenFiles),
  ("ENOSYS", Unsupported),
  ("ENOTSUP", Unsupported),
  ("EOPNOTSUPP", Unsupported),
]

-- Tokens the runtime can write that have no category of their own.
uncategorized : List String
uncategorized = [
  "EUNKNOWN",
  "EIO",
  "ENOMEM",
  "ELOOP",
  "EFBIG",
  "ESPIPE",
  "ETXTBSY",
  "EAI_AGAIN",
  "EAI_FAIL",
  "ECANCELED",
  "",
]

-- Every `Kind` but `Other`.
namedKinds : List Kind
namedKinds = [
  NotFound,
  PermissionDenied,
  NotCapable,
  AlreadyExists,
  NotADirectory,
  IsADirectory,
  DirectoryNotEmpty,
  InvalidInput,
  InvalidData,
  Closed,
  TimedOut,
  WouldBlock,
  Interrupted,
  ConnectionRefused,
  ConnectionReset,
  ConnectionAborted,
  NotConnected,
  BrokenPipe,
  AddressInUse,
  AddressNotAvailable,
  HostNotFound,
  HostUnreachable,
  NetworkUnreachable,
  StorageFull,
  ReadOnlyFilesystem,
  CrossesDevices,
  ResourceBusy,
  TooManyOpenFiles,
  Unsupported,
]

test "each categorized token reads as its category" =
  expectEach
    (map
      (row => (fst row, expectEqual (snd row) (kindOf (fst row))))
      categorized)

test "a token with no category of its own is Other" =
  expectEach
    (map (token => (token, expectEqual Other (kindOf token))) uncategorized)

test "the code new records for a kind reads back as that kind" =
  expectEach
    (map
      (kind => (debug kind, expectEqual kind (kindOf (new kind "").code)))
      namedKinds)

test "every kind but Other has a token in the table" =
  expectEach
    (map
      (kind => (
        debug kind,
        expectSatisfies
          "has a token"
          (wanted => any (row => snd row == wanted) categorized)
          kind,
      ))
      namedKinds)

test "an error raised as Other carries the code EUNKNOWN" =
  expectEqual "EUNKNOWN" (new Other "odd").code

-- # Reading a host's text

test "a token opens the text and the rest is the message" =
  expectEqual
    IoError {
      kind = ConnectionRefused,
      code = "ECONNREFUSED",
      subject = None,
      message = "Connection refused",
    }
    (fromHostText "ECONNREFUSED: Connection refused")

test "text with no token is Other under EUNKNOWN, whole" =
  expectEqual
    IoError {
      kind = Other,
      code = "EUNKNOWN",
      subject = None,
      message = "waitpid failed: Interrupted",
    }
    (fromHostText "waitpid failed: Interrupted")

test "a word that is not all capitals, digits and _ is not a token" = expectAll
  [
    expectEqual "EUNKNOWN" (fromHostText "Error: bad").code,
    expectEqual "EUNKNOWN" (fromHostText "E: bad").code,
    expectEqual "EUNKNOWN" (fromHostText "ENOENT").code,
    expectEqual "EAI_NONAME" (fromHostText "EAI_NONAME: unknown host").code,
    expectEqual "E2BIG" (fromHostText "E2BIG: Argument list too long").code,
  ]

test "a message keeps a later colon" =
  expectEqual "a: b: c" (fromHostText "EIO: a: b: c").message

test "a subject the host led with leaves the message" =
  expectEqual
    IoError {
      kind = PermissionDenied,
      code = "EACCES",
      subject = Some "out/log.txt",
      message = "Permission denied",
    }
    (fromHostTextAt "out/log.txt" "EACCES: out/log.txt: Permission denied")

test "a quoted subject a JavaScript host ended with leaves the message" =
  expectEqual
    "no such file or directory"
    (fromHostTextAt
      "a.txt"
      "ENOENT: no such file or directory, open 'a.txt'").message

test "a message that names another path is kept whole" = expectAll [
  expectEqual
    "b.txt: No such file or directory"
    (fromHostTextAt "a.txt" "ENOENT: b.txt: No such file or directory").message,
  expectEqual
    "no such file or directory, rename 'a.txt' -> 'b.txt'"
    (fromHostTextAt
      "a.txt"
      "ENOENT: no such file or directory, rename 'a.txt' -> 'b.txt'").message,
  expectEqual
    "Connection refused"
    (fromHostTextAt
      "example.com:443"
      "ECONNREFUSED: Connection refused").message,
]

-- # display

test "display leads with the subject" = expectAll [
  expectEqual
    "example.com:443: Connection refused"
    (display
      (fromHostTextAt "example.com:443" "ECONNREFUSED: Connection refused")),
  expectEqual
    "out: already exists"
    (display (newAt "out" AlreadyExists "already exists")),
]

test "display is the message alone when there is no subject" =
  expectEqual
    "Connection refused"
    (display (fromHostText "ECONNREFUSED: Connection refused"))

test "display does not repeat a subject the message opens with" =
  expectEqual
    "data.txt is outside the granted authority []"
    (display
      (fromHostTextAt
        "data.txt"
        "ENOTCAPABLE: data.txt is outside the granted authority []"))

test "toHostText spells an error as a runtime extern does" = expectAll [
  expectEqual
    "ENOENT: a.txt: No such file or directory"
    (toHostText
      (fromHostTextAt "a.txt" "ENOENT: a.txt: No such file or directory")),
  expectEqual
    "ENOENT: a.txt: No such file or directory"
    (toHostText (fromHostTextAt "a.txt" "ENOENT: No such file or directory")),
  expectEqual "EINVAL: bad" (toHostText (new InvalidInput "bad")),
  expectEqual
    "EEXIST: d: already exists"
    (toHostText (newAt "d" AlreadyExists "already exists")),
]

test "toHostText of an error with no code is its display" = expectAll [
  expectEqual "boom" (toHostText (fromHostText "boom")),
  expectEqual "p: boom" (toHostText (fromHostTextAt "p" "boom")),
]

test "toHostText does not name a subject the message already opens with" =
  let refused =
    "ENOTCAPABLE: cfg/../x is outside the granted authority [\"cfg/*\"]"
  expectEqual refused (toHostText (fromHostTextAt "cfg/../x" refused))

prop "fromHostText reads back what toHostText spells" (message : String) =
  let e = new NotFound message
  fromHostText (toHostText e) == e
# DESUGAR
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "Kind" true) (mem "fromHostText" false) (mem "fromHostTextAt" false) (mem "kindOf" false) (mem "new" false) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectSatisfies" false))))
(DTypeSig false "categorized" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))
(DFunDef false "categorized" () (EListLit (ETuple (ELit (LString "ENOENT")) (EVar "NotFound")) (ETuple (ELit (LString "EACCES")) (EVar "PermissionDenied")) (ETuple (ELit (LString "EPERM")) (EVar "PermissionDenied")) (ETuple (ELit (LString "ENOTCAPABLE")) (EVar "NotCapable")) (ETuple (ELit (LString "EEXIST")) (EVar "AlreadyExists")) (ETuple (ELit (LString "ENOTDIR")) (EVar "NotADirectory")) (ETuple (ELit (LString "EISDIR")) (EVar "IsADirectory")) (ETuple (ELit (LString "ENOTEMPTY")) (EVar "DirectoryNotEmpty")) (ETuple (ELit (LString "EINVAL")) (EVar "InvalidInput")) (ETuple (ELit (LString "ENAMETOOLONG")) (EVar "InvalidInput")) (ETuple (ELit (LString "E2BIG")) (EVar "InvalidInput")) (ETuple (ELit (LString "EOVERFLOW")) (EVar "InvalidInput")) (ETuple (ELit (LString "EILSEQ")) (EVar "InvalidData")) (ETuple (ELit (LString "EBADF")) (EVar "Closed")) (ETuple (ELit (LString "ETIMEDOUT")) (EVar "TimedOut")) (ETuple (ELit (LString "EAGAIN")) (EVar "WouldBlock")) (ETuple (ELit (LString "EWOULDBLOCK")) (EVar "WouldBlock")) (ETuple (ELit (LString "EINPROGRESS")) (EVar "WouldBlock")) (ETuple (ELit (LString "EINTR")) (EVar "Interrupted")) (ETuple (ELit (LString "ECONNREFUSED")) (EVar "ConnectionRefused")) (ETuple (ELit (LString "ECONNRESET")) (EVar "ConnectionReset")) (ETuple (ELit (LString "ECONNABORTED")) (EVar "ConnectionAborted")) (ETuple (ELit (LString "ENOTCONN")) (EVar "NotConnected")) (ETuple (ELit (LString "EPIPE")) (EVar "BrokenPipe")) (ETuple (ELit (LString "EADDRINUSE")) (EVar "AddressInUse")) (ETuple (ELit (LString "EADDRNOTAVAIL")) (EVar "AddressNotAvailable")) (ETuple (ELit (LString "EAI_NONAME")) (EVar "HostNotFound")) (ETuple (ELit (LString "EAI_NODATA")) (EVar "HostNotFound")) (ETuple (ELit (LString "EHOSTUNREACH")) (EVar "HostUnreachable")) (ETuple (ELit (LString "EHOSTDOWN")) (EVar "HostUnreachable")) (ETuple (ELit (LString "ENETUNREACH")) (EVar "NetworkUnreachable")) (ETuple (ELit (LString "ENETDOWN")) (EVar "NetworkUnreachable")) (ETuple (ELit (LString "ENOSPC")) (EVar "StorageFull")) (ETuple (ELit (LString "EDQUOT")) (EVar "StorageFull")) (ETuple (ELit (LString "EROFS")) (EVar "ReadOnlyFilesystem")) (ETuple (ELit (LString "EXDEV")) (EVar "CrossesDevices")) (ETuple (ELit (LString "EBUSY")) (EVar "ResourceBusy")) (ETuple (ELit (LString "EMFILE")) (EVar "TooManyOpenFiles")) (ETuple (ELit (LString "ENFILE")) (EVar "TooManyOpenFiles")) (ETuple (ELit (LString "ENOSYS")) (EVar "Unsupported")) (ETuple (ELit (LString "ENOTSUP")) (EVar "Unsupported")) (ETuple (ELit (LString "EOPNOTSUPP")) (EVar "Unsupported"))))
(DTypeSig false "uncategorized" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "uncategorized" () (EListLit (ELit (LString "EUNKNOWN")) (ELit (LString "EIO")) (ELit (LString "ENOMEM")) (ELit (LString "ELOOP")) (ELit (LString "EFBIG")) (ELit (LString "ESPIPE")) (ELit (LString "ETXTBSY")) (ELit (LString "EAI_AGAIN")) (ELit (LString "EAI_FAIL")) (ELit (LString "ECANCELED")) (ELit (LString ""))))
(DTypeSig false "namedKinds" (TyApp (TyCon "List") (TyCon "Kind")))
(DFunDef false "namedKinds" () (EListLit (EVar "NotFound") (EVar "PermissionDenied") (EVar "NotCapable") (EVar "AlreadyExists") (EVar "NotADirectory") (EVar "IsADirectory") (EVar "DirectoryNotEmpty") (EVar "InvalidInput") (EVar "InvalidData") (EVar "Closed") (EVar "TimedOut") (EVar "WouldBlock") (EVar "Interrupted") (EVar "ConnectionRefused") (EVar "ConnectionReset") (EVar "ConnectionAborted") (EVar "NotConnected") (EVar "BrokenPipe") (EVar "AddressInUse") (EVar "AddressNotAvailable") (EVar "HostNotFound") (EVar "HostUnreachable") (EVar "NetworkUnreachable") (EVar "StorageFull") (EVar "ReadOnlyFilesystem") (EVar "CrossesDevices") (EVar "ResourceBusy") (EVar "TooManyOpenFiles") (EVar "Unsupported")))
(DTest false "each categorized token reads as its category" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "snd") (EVar "row"))) (EApp (EVar "kindOf") (EApp (EVar "fst") (EVar "row"))))))) (EVar "categorized"))))
(DTest false "a token with no category of its own is Other" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "token")) (ETuple (EVar "token") (EApp (EApp (EVar "expectEqual") (EVar "Other")) (EApp (EVar "kindOf") (EVar "token")))))) (EVar "uncategorized"))))
(DTest false "the code new records for a kind reads back as that kind" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (EApp (EVar "debug") (EVar "kind")) (EApp (EApp (EVar "expectEqual") (EVar "kind")) (EApp (EVar "kindOf") (EFieldAccess (EApp (EApp (EVar "new") (EVar "kind")) (ELit (LString ""))) "code")))))) (EVar "namedKinds"))))
(DTest false "every kind but Other has a token in the table" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (EApp (EVar "debug") (EVar "kind")) (EApp (EApp (EApp (EVar "expectSatisfies") (ELit (LString "has a token"))) (ELam ((PVar "wanted")) (EApp (EApp (EVar "any") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "snd") (EVar "row")) (EVar "wanted")))) (EVar "categorized")))) (EVar "kind"))))) (EVar "namedKinds"))))
(DTest false "an error raised as Other carries the code EUNKNOWN" (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EApp (EVar "new") (EVar "Other")) (ELit (LString "odd"))) "code")))
(DTest false "a token opens the text and the rest is the message" (EApp (EApp (EVar "expectEqual") (ERecordCreate "IoError" ((fa "kind" (EVar "ConnectionRefused")) (fa "code" (ELit (LString "ECONNREFUSED"))) (fa "subject" (EVar "None")) (fa "message" (ELit (LString "Connection refused")))))) (EApp (EVar "fromHostText") (ELit (LString "ECONNREFUSED: Connection refused")))))
(DTest false "text with no token is Other under EUNKNOWN, whole" (EApp (EApp (EVar "expectEqual") (ERecordCreate "IoError" ((fa "kind" (EVar "Other")) (fa "code" (ELit (LString "EUNKNOWN"))) (fa "subject" (EVar "None")) (fa "message" (ELit (LString "waitpid failed: Interrupted")))))) (EApp (EVar "fromHostText") (ELit (LString "waitpid failed: Interrupted")))))
(DTest false "a word that is not all capitals, digits and _ is not a token" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "Error: bad"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "E: bad"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "ENOENT"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EAI_NONAME"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "EAI_NONAME: unknown host"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "E2BIG"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "E2BIG: Argument list too long"))) "code")))))
(DTest false "a message keeps a later colon" (EApp (EApp (EVar "expectEqual") (ELit (LString "a: b: c"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "EIO: a: b: c"))) "message")))
(DTest false "a subject the host led with leaves the message" (EApp (EApp (EVar "expectEqual") (ERecordCreate "IoError" ((fa "kind" (EVar "PermissionDenied")) (fa "code" (ELit (LString "EACCES"))) (fa "subject" (EApp (EVar "Some") (ELit (LString "out/log.txt")))) (fa "message" (ELit (LString "Permission denied")))))) (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "out/log.txt"))) (ELit (LString "EACCES: out/log.txt: Permission denied")))))
(DTest false "a quoted subject a JavaScript host ended with leaves the message" (EApp (EApp (EVar "expectEqual") (ELit (LString "no such file or directory"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: no such file or directory, open 'a.txt'"))) "message")))
(DTest false "a message that names another path is kept whole" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "b.txt: No such file or directory"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: b.txt: No such file or directory"))) "message")) (EApp (EApp (EVar "expectEqual") (ELit (LString "no such file or directory, rename 'a.txt' -> 'b.txt'"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: no such file or directory, rename 'a.txt' -> 'b.txt'"))) "message")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Connection refused"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "example.com:443"))) (ELit (LString "ECONNREFUSED: Connection refused"))) "message")))))
(DTest false "display leads with the subject" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "example.com:443: Connection refused"))) (EApp (EVar "display") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "example.com:443"))) (ELit (LString "ECONNREFUSED: Connection refused"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "out: already exists"))) (EApp (EVar "display") (EApp (EApp (EApp (EVar "newAt") (ELit (LString "out"))) (EVar "AlreadyExists")) (ELit (LString "already exists"))))))))
(DTest false "display is the message alone when there is no subject" (EApp (EApp (EVar "expectEqual") (ELit (LString "Connection refused"))) (EApp (EVar "display") (EApp (EVar "fromHostText") (ELit (LString "ECONNREFUSED: Connection refused"))))))
(DTest false "display does not repeat a subject the message opens with" (EApp (EApp (EVar "expectEqual") (ELit (LString "data.txt is outside the granted authority []"))) (EApp (EVar "display") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "data.txt"))) (ELit (LString "ENOTCAPABLE: data.txt is outside the granted authority []"))))))
(DTest false "toHostText spells an error as a runtime extern does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: a.txt: No such file or directory"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: a.txt: No such file or directory"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: a.txt: No such file or directory"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: No such file or directory"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL: bad"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "new") (EVar "InvalidInput")) (ELit (LString "bad"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST: d: already exists"))) (EApp (EVar "toHostText") (EApp (EApp (EApp (EVar "newAt") (ELit (LString "d"))) (EVar "AlreadyExists")) (ELit (LString "already exists"))))))))
(DTest false "toHostText of an error with no code is its display" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "boom"))) (EApp (EVar "toHostText") (EApp (EVar "fromHostText") (ELit (LString "boom"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "p: boom"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "p"))) (ELit (LString "boom"))))))))
(DTest false "toHostText does not name a subject the message already opens with" (EBlock (DoLet false false (PVar "refused") (ELit (LString "ENOTCAPABLE: cfg/../x is outside the granted authority [\"cfg/*\"]"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "refused")) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "cfg/../x"))) (EVar "refused")))))))
(DProp false "fromHostText reads back what toHostText spells" ((pp "message" (TyCon "String"))) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "new") (EVar "NotFound")) (EVar "message"))) (DoExpr (EBinOp "==" (EApp (EVar "fromHostText") (EApp (EVar "toHostText") (EVar "e"))) (EVar "e")))))
# MARK
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "Kind" true) (mem "fromHostText" false) (mem "fromHostTextAt" false) (mem "kindOf" false) (mem "new" false) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectSatisfies" false))))
(DTypeSig false "categorized" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))
(DFunDef false "categorized" () (EListLit (ETuple (ELit (LString "ENOENT")) (EVar "NotFound")) (ETuple (ELit (LString "EACCES")) (EVar "PermissionDenied")) (ETuple (ELit (LString "EPERM")) (EVar "PermissionDenied")) (ETuple (ELit (LString "ENOTCAPABLE")) (EVar "NotCapable")) (ETuple (ELit (LString "EEXIST")) (EVar "AlreadyExists")) (ETuple (ELit (LString "ENOTDIR")) (EVar "NotADirectory")) (ETuple (ELit (LString "EISDIR")) (EVar "IsADirectory")) (ETuple (ELit (LString "ENOTEMPTY")) (EVar "DirectoryNotEmpty")) (ETuple (ELit (LString "EINVAL")) (EVar "InvalidInput")) (ETuple (ELit (LString "ENAMETOOLONG")) (EVar "InvalidInput")) (ETuple (ELit (LString "E2BIG")) (EVar "InvalidInput")) (ETuple (ELit (LString "EOVERFLOW")) (EVar "InvalidInput")) (ETuple (ELit (LString "EILSEQ")) (EVar "InvalidData")) (ETuple (ELit (LString "EBADF")) (EVar "Closed")) (ETuple (ELit (LString "ETIMEDOUT")) (EVar "TimedOut")) (ETuple (ELit (LString "EAGAIN")) (EVar "WouldBlock")) (ETuple (ELit (LString "EWOULDBLOCK")) (EVar "WouldBlock")) (ETuple (ELit (LString "EINPROGRESS")) (EVar "WouldBlock")) (ETuple (ELit (LString "EINTR")) (EVar "Interrupted")) (ETuple (ELit (LString "ECONNREFUSED")) (EVar "ConnectionRefused")) (ETuple (ELit (LString "ECONNRESET")) (EVar "ConnectionReset")) (ETuple (ELit (LString "ECONNABORTED")) (EVar "ConnectionAborted")) (ETuple (ELit (LString "ENOTCONN")) (EVar "NotConnected")) (ETuple (ELit (LString "EPIPE")) (EVar "BrokenPipe")) (ETuple (ELit (LString "EADDRINUSE")) (EVar "AddressInUse")) (ETuple (ELit (LString "EADDRNOTAVAIL")) (EVar "AddressNotAvailable")) (ETuple (ELit (LString "EAI_NONAME")) (EVar "HostNotFound")) (ETuple (ELit (LString "EAI_NODATA")) (EVar "HostNotFound")) (ETuple (ELit (LString "EHOSTUNREACH")) (EVar "HostUnreachable")) (ETuple (ELit (LString "EHOSTDOWN")) (EVar "HostUnreachable")) (ETuple (ELit (LString "ENETUNREACH")) (EVar "NetworkUnreachable")) (ETuple (ELit (LString "ENETDOWN")) (EVar "NetworkUnreachable")) (ETuple (ELit (LString "ENOSPC")) (EVar "StorageFull")) (ETuple (ELit (LString "EDQUOT")) (EVar "StorageFull")) (ETuple (ELit (LString "EROFS")) (EVar "ReadOnlyFilesystem")) (ETuple (ELit (LString "EXDEV")) (EVar "CrossesDevices")) (ETuple (ELit (LString "EBUSY")) (EVar "ResourceBusy")) (ETuple (ELit (LString "EMFILE")) (EVar "TooManyOpenFiles")) (ETuple (ELit (LString "ENFILE")) (EVar "TooManyOpenFiles")) (ETuple (ELit (LString "ENOSYS")) (EVar "Unsupported")) (ETuple (ELit (LString "ENOTSUP")) (EVar "Unsupported")) (ETuple (ELit (LString "EOPNOTSUPP")) (EVar "Unsupported"))))
(DTypeSig false "uncategorized" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "uncategorized" () (EListLit (ELit (LString "EUNKNOWN")) (ELit (LString "EIO")) (ELit (LString "ENOMEM")) (ELit (LString "ELOOP")) (ELit (LString "EFBIG")) (ELit (LString "ESPIPE")) (ELit (LString "ETXTBSY")) (ELit (LString "EAI_AGAIN")) (ELit (LString "EAI_FAIL")) (ELit (LString "ECANCELED")) (ELit (LString ""))))
(DTypeSig false "namedKinds" (TyApp (TyCon "List") (TyCon "Kind")))
(DFunDef false "namedKinds" () (EListLit (EVar "NotFound") (EVar "PermissionDenied") (EVar "NotCapable") (EVar "AlreadyExists") (EVar "NotADirectory") (EVar "IsADirectory") (EVar "DirectoryNotEmpty") (EVar "InvalidInput") (EVar "InvalidData") (EVar "Closed") (EVar "TimedOut") (EVar "WouldBlock") (EVar "Interrupted") (EVar "ConnectionRefused") (EVar "ConnectionReset") (EVar "ConnectionAborted") (EVar "NotConnected") (EVar "BrokenPipe") (EVar "AddressInUse") (EVar "AddressNotAvailable") (EVar "HostNotFound") (EVar "HostUnreachable") (EVar "NetworkUnreachable") (EVar "StorageFull") (EVar "ReadOnlyFilesystem") (EVar "CrossesDevices") (EVar "ResourceBusy") (EVar "TooManyOpenFiles") (EVar "Unsupported")))
(DTest false "each categorized token reads as its category" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "snd") (EVar "row"))) (EApp (EVar "kindOf") (EApp (EVar "fst") (EVar "row"))))))) (EVar "categorized"))))
(DTest false "a token with no category of its own is Other" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (ETuple (EVar "token") (EApp (EApp (EVar "expectEqual") (EVar "Other")) (EApp (EVar "kindOf") (EVar "token")))))) (EVar "uncategorized"))))
(DTest false "the code new records for a kind reads back as that kind" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (EApp (EMethodRef "debug") (EVar "kind")) (EApp (EApp (EVar "expectEqual") (EVar "kind")) (EApp (EVar "kindOf") (EFieldAccess (EApp (EApp (EVar "new") (EVar "kind")) (ELit (LString ""))) "code")))))) (EVar "namedKinds"))))
(DTest false "every kind but Other has a token in the table" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (EApp (EMethodRef "debug") (EVar "kind")) (EApp (EApp (EApp (EVar "expectSatisfies") (ELit (LString "has a token"))) (ELam ((PVar "wanted")) (EApp (EApp (EDictApp "any") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "snd") (EVar "row")) (EVar "wanted")))) (EVar "categorized")))) (EVar "kind"))))) (EVar "namedKinds"))))
(DTest false "an error raised as Other carries the code EUNKNOWN" (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EApp (EVar "new") (EVar "Other")) (ELit (LString "odd"))) "code")))
(DTest false "a token opens the text and the rest is the message" (EApp (EApp (EVar "expectEqual") (ERecordCreate "IoError" ((fa "kind" (EVar "ConnectionRefused")) (fa "code" (ELit (LString "ECONNREFUSED"))) (fa "subject" (EVar "None")) (fa "message" (ELit (LString "Connection refused")))))) (EApp (EVar "fromHostText") (ELit (LString "ECONNREFUSED: Connection refused")))))
(DTest false "text with no token is Other under EUNKNOWN, whole" (EApp (EApp (EVar "expectEqual") (ERecordCreate "IoError" ((fa "kind" (EVar "Other")) (fa "code" (ELit (LString "EUNKNOWN"))) (fa "subject" (EVar "None")) (fa "message" (ELit (LString "waitpid failed: Interrupted")))))) (EApp (EVar "fromHostText") (ELit (LString "waitpid failed: Interrupted")))))
(DTest false "a word that is not all capitals, digits and _ is not a token" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "Error: bad"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "E: bad"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EUNKNOWN"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "ENOENT"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EAI_NONAME"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "EAI_NONAME: unknown host"))) "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "E2BIG"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "E2BIG: Argument list too long"))) "code")))))
(DTest false "a message keeps a later colon" (EApp (EApp (EVar "expectEqual") (ELit (LString "a: b: c"))) (EFieldAccess (EApp (EVar "fromHostText") (ELit (LString "EIO: a: b: c"))) "message")))
(DTest false "a subject the host led with leaves the message" (EApp (EApp (EVar "expectEqual") (ERecordCreate "IoError" ((fa "kind" (EVar "PermissionDenied")) (fa "code" (ELit (LString "EACCES"))) (fa "subject" (EApp (EVar "Some") (ELit (LString "out/log.txt")))) (fa "message" (ELit (LString "Permission denied")))))) (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "out/log.txt"))) (ELit (LString "EACCES: out/log.txt: Permission denied")))))
(DTest false "a quoted subject a JavaScript host ended with leaves the message" (EApp (EApp (EVar "expectEqual") (ELit (LString "no such file or directory"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: no such file or directory, open 'a.txt'"))) "message")))
(DTest false "a message that names another path is kept whole" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "b.txt: No such file or directory"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: b.txt: No such file or directory"))) "message")) (EApp (EApp (EVar "expectEqual") (ELit (LString "no such file or directory, rename 'a.txt' -> 'b.txt'"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: no such file or directory, rename 'a.txt' -> 'b.txt'"))) "message")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Connection refused"))) (EFieldAccess (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "example.com:443"))) (ELit (LString "ECONNREFUSED: Connection refused"))) "message")))))
(DTest false "display leads with the subject" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "example.com:443: Connection refused"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "example.com:443"))) (ELit (LString "ECONNREFUSED: Connection refused"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "out: already exists"))) (EApp (EMethodRef "display") (EApp (EApp (EApp (EVar "newAt") (ELit (LString "out"))) (EVar "AlreadyExists")) (ELit (LString "already exists"))))))))
(DTest false "display is the message alone when there is no subject" (EApp (EApp (EVar "expectEqual") (ELit (LString "Connection refused"))) (EApp (EMethodRef "display") (EApp (EVar "fromHostText") (ELit (LString "ECONNREFUSED: Connection refused"))))))
(DTest false "display does not repeat a subject the message opens with" (EApp (EApp (EVar "expectEqual") (ELit (LString "data.txt is outside the granted authority []"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "data.txt"))) (ELit (LString "ENOTCAPABLE: data.txt is outside the granted authority []"))))))
(DTest false "toHostText spells an error as a runtime extern does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: a.txt: No such file or directory"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: a.txt: No such file or directory"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: a.txt: No such file or directory"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "a.txt"))) (ELit (LString "ENOENT: No such file or directory"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL: bad"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "new") (EVar "InvalidInput")) (ELit (LString "bad"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST: d: already exists"))) (EApp (EVar "toHostText") (EApp (EApp (EApp (EVar "newAt") (ELit (LString "d"))) (EVar "AlreadyExists")) (ELit (LString "already exists"))))))))
(DTest false "toHostText of an error with no code is its display" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "boom"))) (EApp (EVar "toHostText") (EApp (EVar "fromHostText") (ELit (LString "boom"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "p: boom"))) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "p"))) (ELit (LString "boom"))))))))
(DTest false "toHostText does not name a subject the message already opens with" (EBlock (DoLet false false (PVar "refused") (ELit (LString "ENOTCAPABLE: cfg/../x is outside the granted authority [\"cfg/*\"]"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "refused")) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (ELit (LString "cfg/../x"))) (EVar "refused")))))))
(DProp false "fromHostText reads back what toHostText spells" ((pp "message" (TyCon "String"))) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "new") (EVar "NotFound")) (EVar "message"))) (DoExpr (EBinOp "==" (EApp (EVar "fromHostText") (EApp (EVar "toHostText") (EVar "e"))) (EVar "e")))))
