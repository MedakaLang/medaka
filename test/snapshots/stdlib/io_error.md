# META
source_lines=295
stages=DESUGAR,MARK
# SOURCE
{- | The error a file or network operation fails with.

   An `IoError` says what kind of failure it was, what the call was about and
   what the host said. Branch on `kind`, which is the same on every platform,
   and show the error with `display`:

   ```medaka
   import io_error.{IoError, Kind(..)}

   report : IoError -> String
   report e = match e.kind
     NotFound => "nothing there yet"
     PermissionDenied => "not allowed: \{display e}"
     _ => display e
   ```

   `code` keeps the host's own name for the failure, such as `"ENOENT"`, for
   a log or for a case `Kind` does not tell apart. -}

import string.{
  drop,
  indexOf,
  lastIndexOf,
  startsWith,
  stripPrefix,
  stripSuffix,
  take,
  toChars,
}
import char.{isDigit, isUpperAscii}

-- # The error

{- | The portable category of a failure.

   `NotCapable` is a path or host outside the authority the program was
   granted. `InvalidData` is content that could not be read as asked, such as
   a file that is not UTF-8. `Closed` is a handle used after it was closed.
   `Other` is every failure with no category of its own; its `code` still
   names it. -}
public export data Kind =
  | NotFound
  | PermissionDenied
  | NotCapable
  | AlreadyExists
  | NotADirectory
  | IsADirectory
  | DirectoryNotEmpty
  | InvalidInput
  | InvalidData
  | Closed
  | TimedOut
  | WouldBlock
  | Interrupted
  | ConnectionRefused
  | ConnectionReset
  | ConnectionAborted
  | NotConnected
  | BrokenPipe
  | AddressInUse
  | AddressNotAvailable
  | HostNotFound
  | HostUnreachable
  | NetworkUnreachable
  | StorageFull
  | ReadOnlyFilesystem
  | CrossesDevices
  | ResourceBusy
  | TooManyOpenFiles
  | Unsupported
  | Other
  deriving (Eq, Debug)

{- | A failed file or network operation.

   `kind` is the portable category. `code` is the host's token for the
   failure, such as `"ENOENT"`, or `"EUNKNOWN"` when the host named none.
   `subject` is the path or `host:port` the failing call named, when it named
   one. `message` is the host's text, without the token and without the
   subject. -}
public export data IoError = IoError {
  kind : Kind,
  code : String,
  subject : Option String,
  message : String,
} deriving (Eq, Debug)

{- | `display` renders the subject and the message, as `out/log.txt:
   Permission denied`, and the message alone when there is no subject. -}
export impl Display IoError where
  display e = match e.subject
    Some subject if not (startsWith subject e.message) =>
      "\{subject}: \{e.message}"
    _ => e.message

-- > display (fromHostTextAt "out/log.txt" "EACCES: out/log.txt: Permission denied")
-- "out/log.txt: Permission denied"
-- > display (fromHostText "ECONNREFUSED: Connection refused")
-- "Connection refused"

-- # Building one

{- | An error of `kind` that this program raises itself, with no subject.

   `code` is the token a host uses for that kind.

   > (new InvalidInput "a port is between 0 and 65535").code
   "EINVAL" -}
export
new : Kind -> String -> IoError
new kind message = IoError {
  kind = kind,
  code = tokenOf kind,
  subject = None,
  message = message,
}

{- | An error of `kind` about `subject` that this program raises itself.

   > display (newAt "out" AlreadyExists "already exists")
   "out: already exists" -}
export
newAt : String -> Kind -> String -> IoError
newAt subject kind message = { new kind message | subject = Some subject }

{- | The error that a `runtime` extern's `Err` text describes.

   The text opens with the host's token, as in `"ENOENT: No such file or
   directory"`. Text with no token gives `Other` and the code `"EUNKNOWN"`,
   with the whole text as the message.

   > (fromHostText "ENOENT: No such file or directory").kind
   NotFound
   > (fromHostText "ENOENT: No such file or directory").message
   "No such file or directory" -}
export
fromHostText : String -> IoError
fromHostText text = match splitToken text
  (code, message) => IoError {
    kind = kindOf code,
    code = code,
    subject = None,
    message = message,
  }

{- | The error that a `runtime` extern's `Err` text describes, for a call
   that named `subject`.

   Where the host repeated the subject in its text, the message drops it.

   > (fromHostTextAt "a.txt" "ENOENT: a.txt: No such file or directory").message
   "No such file or directory" -}
export
fromHostTextAt : String -> String -> IoError
fromHostTextAt subject text =
  let e = fromHostText text
  { e | subject = Some subject, message = withoutSubject subject e.message }

-- > (fromHostTextAt "a.txt" "ENOENT: no such file or directory, open 'a.txt'").message
-- "no such file or directory"
-- > (fromHostTextAt "a.txt" "ENOTCAPABLE: a.txt is outside the granted authority []").message
-- "a.txt is outside the granted authority []"

{- | The error as the text a `runtime` extern's `Err` carries: the code,
   then what `display` gives.

   `fromHostText` reads the text back as the same error. An error with no
   code, one whose `code` is `"EUNKNOWN"`, is its `display` alone.

   > toHostText (fromHostTextAt "a.txt" "ENOENT: a.txt: No such file or directory")
   "ENOENT: a.txt: No such file or directory"
   > toHostText (fromHostText "boom")
   "boom" -}
export
toHostText : IoError -> String
toHostText e =
  if e.code == "EUNKNOWN" then display e else "\{e.code}: \{display e}"

{- | The category of a host token.

   A token with no category of its own is `Other`.

   > kindOf "EEXIST"
   AlreadyExists
   > kindOf "EAI_NONAME"
   HostNotFound -}
export
kindOf : String -> Kind
kindOf "ENOENT" = NotFound
kindOf "EACCES" = PermissionDenied
kindOf "EPERM" = PermissionDenied
kindOf "ENOTCAPABLE" = NotCapable
kindOf "EEXIST" = AlreadyExists
kindOf "ENOTDIR" = NotADirectory
kindOf "EISDIR" = IsADirectory
kindOf "ENOTEMPTY" = DirectoryNotEmpty
kindOf "EINVAL" = InvalidInput
kindOf "ENAMETOOLONG" = InvalidInput
kindOf "E2BIG" = InvalidInput
kindOf "EOVERFLOW" = InvalidInput
kindOf "EILSEQ" = InvalidData
kindOf "EBADF" = Closed
kindOf "ETIMEDOUT" = TimedOut
kindOf "EAGAIN" = WouldBlock
kindOf "EWOULDBLOCK" = WouldBlock
kindOf "EINPROGRESS" = WouldBlock
kindOf "EINTR" = Interrupted
kindOf "ECONNREFUSED" = ConnectionRefused
kindOf "ECONNRESET" = ConnectionReset
kindOf "ECONNABORTED" = ConnectionAborted
kindOf "ENOTCONN" = NotConnected
kindOf "EPIPE" = BrokenPipe
kindOf "EADDRINUSE" = AddressInUse
kindOf "EADDRNOTAVAIL" = AddressNotAvailable
kindOf "EAI_NONAME" = HostNotFound
kindOf "EAI_NODATA" = HostNotFound
kindOf "EHOSTUNREACH" = HostUnreachable
kindOf "EHOSTDOWN" = HostUnreachable
kindOf "ENETUNREACH" = NetworkUnreachable
kindOf "ENETDOWN" = NetworkUnreachable
kindOf "ENOSPC" = StorageFull
kindOf "EDQUOT" = StorageFull
kindOf "EROFS" = ReadOnlyFilesystem
kindOf "EXDEV" = CrossesDevices
kindOf "EBUSY" = ResourceBusy
kindOf "EMFILE" = TooManyOpenFiles
kindOf "ENFILE" = TooManyOpenFiles
kindOf "ENOSYS" = Unsupported
kindOf "ENOTSUP" = Unsupported
kindOf "EOPNOTSUPP" = Unsupported
kindOf _ = Other

-- The token `new` records for an error of [kind]: the first token `kindOf`
-- reads as that kind.
tokenOf : Kind -> String
tokenOf NotFound = "ENOENT"
tokenOf PermissionDenied = "EACCES"
tokenOf NotCapable = "ENOTCAPABLE"
tokenOf AlreadyExists = "EEXIST"
tokenOf NotADirectory = "ENOTDIR"
tokenOf IsADirectory = "EISDIR"
tokenOf DirectoryNotEmpty = "ENOTEMPTY"
tokenOf InvalidInput = "EINVAL"
tokenOf InvalidData = "EILSEQ"
tokenOf Closed = "EBADF"
tokenOf TimedOut = "ETIMEDOUT"
tokenOf WouldBlock = "EAGAIN"
tokenOf Interrupted = "EINTR"
tokenOf ConnectionRefused = "ECONNREFUSED"
tokenOf ConnectionReset = "ECONNRESET"
tokenOf ConnectionAborted = "ECONNABORTED"
tokenOf NotConnected = "ENOTCONN"
tokenOf BrokenPipe = "EPIPE"
tokenOf AddressInUse = "EADDRINUSE"
tokenOf AddressNotAvailable = "EADDRNOTAVAIL"
tokenOf HostNotFound = "EAI_NONAME"
tokenOf HostUnreachable = "EHOSTUNREACH"
tokenOf NetworkUnreachable = "ENETUNREACH"
tokenOf StorageFull = "ENOSPC"
tokenOf ReadOnlyFilesystem = "EROFS"
tokenOf CrossesDevices = "EXDEV"
tokenOf ResourceBusy = "EBUSY"
tokenOf TooManyOpenFiles = "EMFILE"
tokenOf Unsupported = "ENOSYS"
tokenOf Other = "EUNKNOWN"

-- # Reading the host's text

-- [text] as its token and the message after the token's `": "`. A token is an
-- `E` followed by one or more of `A-Z`, `0-9` and `_`; text that opens with no
-- token is all message, under `EUNKNOWN`.
splitToken : String -> (String, String)
splitToken text = match indexOf ": " text
  Some i if isToken (take i text) => (take i text, drop (i + 2) text)
  _ => ("EUNKNOWN", text)

isToken : String -> Bool
isToken word = match stripPrefix "E" word
  Some rest => rest /= "" && all isTokenChar (toChars rest)
  None => False

isTokenChar : Char -> Bool
isTokenChar c = isUpperAscii c || isDigit c || c == '_'

-- [message] without the [subject] the host wrote into it. A native host
-- leads with it (`a.txt: No such file or directory`); a JavaScript host ends
-- with the call and the quoted path (`no such file or directory, open
-- 'a.txt'`). Any other wording is kept whole.
withoutSubject : String -> String -> String
withoutSubject subject message = match stripPrefix "\{subject}: " message
  Some rest => rest
  None => match stripSuffix "'\{subject}'" message
    Some head =>
      optionOr message (map (i => take i head) (lastIndexOf ", " head))
    None => message
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "drop" false) (mem "indexOf" false) (mem "lastIndexOf" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false) (mem "toChars" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isUpperAscii" false))))
(DData Public "Kind" () ((variant "NotFound" (ConPos)) (variant "PermissionDenied" (ConPos)) (variant "NotCapable" (ConPos)) (variant "AlreadyExists" (ConPos)) (variant "NotADirectory" (ConPos)) (variant "IsADirectory" (ConPos)) (variant "DirectoryNotEmpty" (ConPos)) (variant "InvalidInput" (ConPos)) (variant "InvalidData" (ConPos)) (variant "Closed" (ConPos)) (variant "TimedOut" (ConPos)) (variant "WouldBlock" (ConPos)) (variant "Interrupted" (ConPos)) (variant "ConnectionRefused" (ConPos)) (variant "ConnectionReset" (ConPos)) (variant "ConnectionAborted" (ConPos)) (variant "NotConnected" (ConPos)) (variant "BrokenPipe" (ConPos)) (variant "AddressInUse" (ConPos)) (variant "AddressNotAvailable" (ConPos)) (variant "HostNotFound" (ConPos)) (variant "HostUnreachable" (ConPos)) (variant "NetworkUnreachable" (ConPos)) (variant "StorageFull" (ConPos)) (variant "ReadOnlyFilesystem" (ConPos)) (variant "CrossesDevices" (ConPos)) (variant "ResourceBusy" (ConPos)) (variant "TooManyOpenFiles" (ConPos)) (variant "Unsupported" (ConPos)) (variant "Other" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Kind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple (PCon "PermissionDenied") (PCon "PermissionDenied")) () (EVar "True")) (arm (PTuple (PCon "NotCapable") (PCon "NotCapable")) () (EVar "True")) (arm (PTuple (PCon "AlreadyExists") (PCon "AlreadyExists")) () (EVar "True")) (arm (PTuple (PCon "NotADirectory") (PCon "NotADirectory")) () (EVar "True")) (arm (PTuple (PCon "IsADirectory") (PCon "IsADirectory")) () (EVar "True")) (arm (PTuple (PCon "DirectoryNotEmpty") (PCon "DirectoryNotEmpty")) () (EVar "True")) (arm (PTuple (PCon "InvalidInput") (PCon "InvalidInput")) () (EVar "True")) (arm (PTuple (PCon "InvalidData") (PCon "InvalidData")) () (EVar "True")) (arm (PTuple (PCon "Closed") (PCon "Closed")) () (EVar "True")) (arm (PTuple (PCon "TimedOut") (PCon "TimedOut")) () (EVar "True")) (arm (PTuple (PCon "WouldBlock") (PCon "WouldBlock")) () (EVar "True")) (arm (PTuple (PCon "Interrupted") (PCon "Interrupted")) () (EVar "True")) (arm (PTuple (PCon "ConnectionRefused") (PCon "ConnectionRefused")) () (EVar "True")) (arm (PTuple (PCon "ConnectionReset") (PCon "ConnectionReset")) () (EVar "True")) (arm (PTuple (PCon "ConnectionAborted") (PCon "ConnectionAborted")) () (EVar "True")) (arm (PTuple (PCon "NotConnected") (PCon "NotConnected")) () (EVar "True")) (arm (PTuple (PCon "BrokenPipe") (PCon "BrokenPipe")) () (EVar "True")) (arm (PTuple (PCon "AddressInUse") (PCon "AddressInUse")) () (EVar "True")) (arm (PTuple (PCon "AddressNotAvailable") (PCon "AddressNotAvailable")) () (EVar "True")) (arm (PTuple (PCon "HostNotFound") (PCon "HostNotFound")) () (EVar "True")) (arm (PTuple (PCon "HostUnreachable") (PCon "HostUnreachable")) () (EVar "True")) (arm (PTuple (PCon "NetworkUnreachable") (PCon "NetworkUnreachable")) () (EVar "True")) (arm (PTuple (PCon "StorageFull") (PCon "StorageFull")) () (EVar "True")) (arm (PTuple (PCon "ReadOnlyFilesystem") (PCon "ReadOnlyFilesystem")) () (EVar "True")) (arm (PTuple (PCon "CrossesDevices") (PCon "CrossesDevices")) () (EVar "True")) (arm (PTuple (PCon "ResourceBusy") (PCon "ResourceBusy")) () (EVar "True")) (arm (PTuple (PCon "TooManyOpenFiles") (PCon "TooManyOpenFiles")) () (EVar "True")) (arm (PTuple (PCon "Unsupported") (PCon "Unsupported")) () (EVar "True")) (arm (PTuple (PCon "Other") (PCon "Other")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Kind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotFound") () (ELit (LString "NotFound"))) (arm (PCon "PermissionDenied") () (ELit (LString "PermissionDenied"))) (arm (PCon "NotCapable") () (ELit (LString "NotCapable"))) (arm (PCon "AlreadyExists") () (ELit (LString "AlreadyExists"))) (arm (PCon "NotADirectory") () (ELit (LString "NotADirectory"))) (arm (PCon "IsADirectory") () (ELit (LString "IsADirectory"))) (arm (PCon "DirectoryNotEmpty") () (ELit (LString "DirectoryNotEmpty"))) (arm (PCon "InvalidInput") () (ELit (LString "InvalidInput"))) (arm (PCon "InvalidData") () (ELit (LString "InvalidData"))) (arm (PCon "Closed") () (ELit (LString "Closed"))) (arm (PCon "TimedOut") () (ELit (LString "TimedOut"))) (arm (PCon "WouldBlock") () (ELit (LString "WouldBlock"))) (arm (PCon "Interrupted") () (ELit (LString "Interrupted"))) (arm (PCon "ConnectionRefused") () (ELit (LString "ConnectionRefused"))) (arm (PCon "ConnectionReset") () (ELit (LString "ConnectionReset"))) (arm (PCon "ConnectionAborted") () (ELit (LString "ConnectionAborted"))) (arm (PCon "NotConnected") () (ELit (LString "NotConnected"))) (arm (PCon "BrokenPipe") () (ELit (LString "BrokenPipe"))) (arm (PCon "AddressInUse") () (ELit (LString "AddressInUse"))) (arm (PCon "AddressNotAvailable") () (ELit (LString "AddressNotAvailable"))) (arm (PCon "HostNotFound") () (ELit (LString "HostNotFound"))) (arm (PCon "HostUnreachable") () (ELit (LString "HostUnreachable"))) (arm (PCon "NetworkUnreachable") () (ELit (LString "NetworkUnreachable"))) (arm (PCon "StorageFull") () (ELit (LString "StorageFull"))) (arm (PCon "ReadOnlyFilesystem") () (ELit (LString "ReadOnlyFilesystem"))) (arm (PCon "CrossesDevices") () (ELit (LString "CrossesDevices"))) (arm (PCon "ResourceBusy") () (ELit (LString "ResourceBusy"))) (arm (PCon "TooManyOpenFiles") () (ELit (LString "TooManyOpenFiles"))) (arm (PCon "Unsupported") () (ELit (LString "Unsupported"))) (arm (PCon "Other") () (ELit (LString "Other")))))))
(DData Public "IoError" () ((variant "IoError" (ConNamed (field "kind" (TyCon "Kind")) (field "code" (TyCon "String")) (field "subject" (TyApp (TyCon "Option") (TyCon "String"))) (field "message" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "IoError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "IoError" ((rf "kind" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "subject" (PVar "$der$a2")) (rf "message" (PVar "$der$a3"))) false) (PRec "IoError" ((rf "kind" (PVar "$der$b0")) (rf "code" (PVar "$der$b1")) (rf "subject" (PVar "$der$b2")) (rf "message" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "IoError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "IoError" ((rf "kind" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "subject" (PVar "$der$a2")) (rf "message" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "IoError {")) (ELit (LString " kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", code = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", subject = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DImpl true "Display" ((TyCon "IoError")) () ((im "display" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "subject") (arm (PCon "Some" (PVar "subject")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "subject")) (EFieldAccess (EVar "e") "message"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "message"))) (ELit (LString "")))) (arm PWild () (EFieldAccess (EVar "e") "message"))))))
(DTypeSig true "new" (TyFun (TyCon "Kind") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "new" ((PVar "kind") (PVar "message")) (ERecordCreate "IoError" ((fa "kind" (EVar "kind")) (fa "code" (EApp (EVar "tokenOf") (EVar "kind"))) (fa "subject" (EVar "None")) (fa "message" (EVar "message")))))
(DTypeSig true "newAt" (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "newAt" ((PVar "subject") (PVar "kind") (PVar "message")) (ERecordUpdate (EApp (EApp (EVar "new") (EVar "kind")) (EVar "message")) ((fa "subject" (EApp (EVar "Some") (EVar "subject"))))))
(DTypeSig true "fromHostText" (TyFun (TyCon "String") (TyCon "IoError")))
(DFunDef false "fromHostText" ((PVar "text")) (EMatch (EApp (EVar "splitToken") (EVar "text")) (arm (PTuple (PVar "code") (PVar "message")) () (ERecordCreate "IoError" ((fa "kind" (EApp (EVar "kindOf") (EVar "code"))) (fa "code" (EVar "code")) (fa "subject" (EVar "None")) (fa "message" (EVar "message")))))))
(DTypeSig true "fromHostTextAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "fromHostTextAt" ((PVar "subject") (PVar "text")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "fromHostText") (EVar "text"))) (DoExpr (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "subject"))) (fa "message" (EApp (EApp (EVar "withoutSubject") (EVar "subject")) (EFieldAccess (EVar "e") "message"))))))))
(DTypeSig true "toHostText" (TyFun (TyCon "IoError") (TyCon "String")))
(DFunDef false "toHostText" ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "code") (ELit (LString "EUNKNOWN"))) (EApp (EVar "display") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))))
(DTypeSig true "kindOf" (TyFun (TyCon "String") (TyCon "Kind")))
(DFunDef false "kindOf" ((PLit (LString "ENOENT"))) (EVar "NotFound"))
(DFunDef false "kindOf" ((PLit (LString "EACCES"))) (EVar "PermissionDenied"))
(DFunDef false "kindOf" ((PLit (LString "EPERM"))) (EVar "PermissionDenied"))
(DFunDef false "kindOf" ((PLit (LString "ENOTCAPABLE"))) (EVar "NotCapable"))
(DFunDef false "kindOf" ((PLit (LString "EEXIST"))) (EVar "AlreadyExists"))
(DFunDef false "kindOf" ((PLit (LString "ENOTDIR"))) (EVar "NotADirectory"))
(DFunDef false "kindOf" ((PLit (LString "EISDIR"))) (EVar "IsADirectory"))
(DFunDef false "kindOf" ((PLit (LString "ENOTEMPTY"))) (EVar "DirectoryNotEmpty"))
(DFunDef false "kindOf" ((PLit (LString "EINVAL"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "ENAMETOOLONG"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "E2BIG"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "EOVERFLOW"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "EILSEQ"))) (EVar "InvalidData"))
(DFunDef false "kindOf" ((PLit (LString "EBADF"))) (EVar "Closed"))
(DFunDef false "kindOf" ((PLit (LString "ETIMEDOUT"))) (EVar "TimedOut"))
(DFunDef false "kindOf" ((PLit (LString "EAGAIN"))) (EVar "WouldBlock"))
(DFunDef false "kindOf" ((PLit (LString "EWOULDBLOCK"))) (EVar "WouldBlock"))
(DFunDef false "kindOf" ((PLit (LString "EINPROGRESS"))) (EVar "WouldBlock"))
(DFunDef false "kindOf" ((PLit (LString "EINTR"))) (EVar "Interrupted"))
(DFunDef false "kindOf" ((PLit (LString "ECONNREFUSED"))) (EVar "ConnectionRefused"))
(DFunDef false "kindOf" ((PLit (LString "ECONNRESET"))) (EVar "ConnectionReset"))
(DFunDef false "kindOf" ((PLit (LString "ECONNABORTED"))) (EVar "ConnectionAborted"))
(DFunDef false "kindOf" ((PLit (LString "ENOTCONN"))) (EVar "NotConnected"))
(DFunDef false "kindOf" ((PLit (LString "EPIPE"))) (EVar "BrokenPipe"))
(DFunDef false "kindOf" ((PLit (LString "EADDRINUSE"))) (EVar "AddressInUse"))
(DFunDef false "kindOf" ((PLit (LString "EADDRNOTAVAIL"))) (EVar "AddressNotAvailable"))
(DFunDef false "kindOf" ((PLit (LString "EAI_NONAME"))) (EVar "HostNotFound"))
(DFunDef false "kindOf" ((PLit (LString "EAI_NODATA"))) (EVar "HostNotFound"))
(DFunDef false "kindOf" ((PLit (LString "EHOSTUNREACH"))) (EVar "HostUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "EHOSTDOWN"))) (EVar "HostUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "ENETUNREACH"))) (EVar "NetworkUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "ENETDOWN"))) (EVar "NetworkUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "ENOSPC"))) (EVar "StorageFull"))
(DFunDef false "kindOf" ((PLit (LString "EDQUOT"))) (EVar "StorageFull"))
(DFunDef false "kindOf" ((PLit (LString "EROFS"))) (EVar "ReadOnlyFilesystem"))
(DFunDef false "kindOf" ((PLit (LString "EXDEV"))) (EVar "CrossesDevices"))
(DFunDef false "kindOf" ((PLit (LString "EBUSY"))) (EVar "ResourceBusy"))
(DFunDef false "kindOf" ((PLit (LString "EMFILE"))) (EVar "TooManyOpenFiles"))
(DFunDef false "kindOf" ((PLit (LString "ENFILE"))) (EVar "TooManyOpenFiles"))
(DFunDef false "kindOf" ((PLit (LString "ENOSYS"))) (EVar "Unsupported"))
(DFunDef false "kindOf" ((PLit (LString "ENOTSUP"))) (EVar "Unsupported"))
(DFunDef false "kindOf" ((PLit (LString "EOPNOTSUPP"))) (EVar "Unsupported"))
(DFunDef false "kindOf" (PWild) (EVar "Other"))
(DTypeSig false "tokenOf" (TyFun (TyCon "Kind") (TyCon "String")))
(DFunDef false "tokenOf" ((PCon "NotFound")) (ELit (LString "ENOENT")))
(DFunDef false "tokenOf" ((PCon "PermissionDenied")) (ELit (LString "EACCES")))
(DFunDef false "tokenOf" ((PCon "NotCapable")) (ELit (LString "ENOTCAPABLE")))
(DFunDef false "tokenOf" ((PCon "AlreadyExists")) (ELit (LString "EEXIST")))
(DFunDef false "tokenOf" ((PCon "NotADirectory")) (ELit (LString "ENOTDIR")))
(DFunDef false "tokenOf" ((PCon "IsADirectory")) (ELit (LString "EISDIR")))
(DFunDef false "tokenOf" ((PCon "DirectoryNotEmpty")) (ELit (LString "ENOTEMPTY")))
(DFunDef false "tokenOf" ((PCon "InvalidInput")) (ELit (LString "EINVAL")))
(DFunDef false "tokenOf" ((PCon "InvalidData")) (ELit (LString "EILSEQ")))
(DFunDef false "tokenOf" ((PCon "Closed")) (ELit (LString "EBADF")))
(DFunDef false "tokenOf" ((PCon "TimedOut")) (ELit (LString "ETIMEDOUT")))
(DFunDef false "tokenOf" ((PCon "WouldBlock")) (ELit (LString "EAGAIN")))
(DFunDef false "tokenOf" ((PCon "Interrupted")) (ELit (LString "EINTR")))
(DFunDef false "tokenOf" ((PCon "ConnectionRefused")) (ELit (LString "ECONNREFUSED")))
(DFunDef false "tokenOf" ((PCon "ConnectionReset")) (ELit (LString "ECONNRESET")))
(DFunDef false "tokenOf" ((PCon "ConnectionAborted")) (ELit (LString "ECONNABORTED")))
(DFunDef false "tokenOf" ((PCon "NotConnected")) (ELit (LString "ENOTCONN")))
(DFunDef false "tokenOf" ((PCon "BrokenPipe")) (ELit (LString "EPIPE")))
(DFunDef false "tokenOf" ((PCon "AddressInUse")) (ELit (LString "EADDRINUSE")))
(DFunDef false "tokenOf" ((PCon "AddressNotAvailable")) (ELit (LString "EADDRNOTAVAIL")))
(DFunDef false "tokenOf" ((PCon "HostNotFound")) (ELit (LString "EAI_NONAME")))
(DFunDef false "tokenOf" ((PCon "HostUnreachable")) (ELit (LString "EHOSTUNREACH")))
(DFunDef false "tokenOf" ((PCon "NetworkUnreachable")) (ELit (LString "ENETUNREACH")))
(DFunDef false "tokenOf" ((PCon "StorageFull")) (ELit (LString "ENOSPC")))
(DFunDef false "tokenOf" ((PCon "ReadOnlyFilesystem")) (ELit (LString "EROFS")))
(DFunDef false "tokenOf" ((PCon "CrossesDevices")) (ELit (LString "EXDEV")))
(DFunDef false "tokenOf" ((PCon "ResourceBusy")) (ELit (LString "EBUSY")))
(DFunDef false "tokenOf" ((PCon "TooManyOpenFiles")) (ELit (LString "EMFILE")))
(DFunDef false "tokenOf" ((PCon "Unsupported")) (ELit (LString "ENOSYS")))
(DFunDef false "tokenOf" ((PCon "Other")) (ELit (LString "EUNKNOWN")))
(DTypeSig false "splitToken" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitToken" ((PVar "text")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ": "))) (EVar "text")) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EVar "isToken") (EApp (EApp (EVar "take") (EVar "i")) (EVar "text"))))) (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "text")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "text")))) (arm PWild () (ETuple (ELit (LString "EUNKNOWN")) (EVar "text")))))
(DTypeSig false "isToken" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isToken" ((PVar "word")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "E"))) (EVar "word")) (arm (PCon "Some" (PVar "rest")) () (EBinOp "&&" (EBinOp "/=" (EVar "rest") (ELit (LString ""))) (EApp (EApp (EVar "all") (EVar "isTokenChar")) (EApp (EVar "toChars") (EVar "rest"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isTokenChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isTokenChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUpperAscii") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "withoutSubject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withoutSubject" ((PVar "subject") (PVar "message")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": ")))) (EVar "message")) (arm (PCon "Some" (PVar "rest")) () (EVar "rest")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stripSuffix") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "'")))) (EVar "message")) (arm (PCon "Some" (PVar "head")) () (EApp (EApp (EVar "optionOr") (EVar "message")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "take") (EVar "i")) (EVar "head")))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString ", "))) (EVar "head"))))) (arm (PCon "None") () (EVar "message"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "drop" false) (mem "indexOf" false) (mem "lastIndexOf" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false) (mem "toChars" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isUpperAscii" false))))
(DData Public "Kind" () ((variant "NotFound" (ConPos)) (variant "PermissionDenied" (ConPos)) (variant "NotCapable" (ConPos)) (variant "AlreadyExists" (ConPos)) (variant "NotADirectory" (ConPos)) (variant "IsADirectory" (ConPos)) (variant "DirectoryNotEmpty" (ConPos)) (variant "InvalidInput" (ConPos)) (variant "InvalidData" (ConPos)) (variant "Closed" (ConPos)) (variant "TimedOut" (ConPos)) (variant "WouldBlock" (ConPos)) (variant "Interrupted" (ConPos)) (variant "ConnectionRefused" (ConPos)) (variant "ConnectionReset" (ConPos)) (variant "ConnectionAborted" (ConPos)) (variant "NotConnected" (ConPos)) (variant "BrokenPipe" (ConPos)) (variant "AddressInUse" (ConPos)) (variant "AddressNotAvailable" (ConPos)) (variant "HostNotFound" (ConPos)) (variant "HostUnreachable" (ConPos)) (variant "NetworkUnreachable" (ConPos)) (variant "StorageFull" (ConPos)) (variant "ReadOnlyFilesystem" (ConPos)) (variant "CrossesDevices" (ConPos)) (variant "ResourceBusy" (ConPos)) (variant "TooManyOpenFiles" (ConPos)) (variant "Unsupported" (ConPos)) (variant "Other" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Kind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple (PCon "PermissionDenied") (PCon "PermissionDenied")) () (EVar "True")) (arm (PTuple (PCon "NotCapable") (PCon "NotCapable")) () (EVar "True")) (arm (PTuple (PCon "AlreadyExists") (PCon "AlreadyExists")) () (EVar "True")) (arm (PTuple (PCon "NotADirectory") (PCon "NotADirectory")) () (EVar "True")) (arm (PTuple (PCon "IsADirectory") (PCon "IsADirectory")) () (EVar "True")) (arm (PTuple (PCon "DirectoryNotEmpty") (PCon "DirectoryNotEmpty")) () (EVar "True")) (arm (PTuple (PCon "InvalidInput") (PCon "InvalidInput")) () (EVar "True")) (arm (PTuple (PCon "InvalidData") (PCon "InvalidData")) () (EVar "True")) (arm (PTuple (PCon "Closed") (PCon "Closed")) () (EVar "True")) (arm (PTuple (PCon "TimedOut") (PCon "TimedOut")) () (EVar "True")) (arm (PTuple (PCon "WouldBlock") (PCon "WouldBlock")) () (EVar "True")) (arm (PTuple (PCon "Interrupted") (PCon "Interrupted")) () (EVar "True")) (arm (PTuple (PCon "ConnectionRefused") (PCon "ConnectionRefused")) () (EVar "True")) (arm (PTuple (PCon "ConnectionReset") (PCon "ConnectionReset")) () (EVar "True")) (arm (PTuple (PCon "ConnectionAborted") (PCon "ConnectionAborted")) () (EVar "True")) (arm (PTuple (PCon "NotConnected") (PCon "NotConnected")) () (EVar "True")) (arm (PTuple (PCon "BrokenPipe") (PCon "BrokenPipe")) () (EVar "True")) (arm (PTuple (PCon "AddressInUse") (PCon "AddressInUse")) () (EVar "True")) (arm (PTuple (PCon "AddressNotAvailable") (PCon "AddressNotAvailable")) () (EVar "True")) (arm (PTuple (PCon "HostNotFound") (PCon "HostNotFound")) () (EVar "True")) (arm (PTuple (PCon "HostUnreachable") (PCon "HostUnreachable")) () (EVar "True")) (arm (PTuple (PCon "NetworkUnreachable") (PCon "NetworkUnreachable")) () (EVar "True")) (arm (PTuple (PCon "StorageFull") (PCon "StorageFull")) () (EVar "True")) (arm (PTuple (PCon "ReadOnlyFilesystem") (PCon "ReadOnlyFilesystem")) () (EVar "True")) (arm (PTuple (PCon "CrossesDevices") (PCon "CrossesDevices")) () (EVar "True")) (arm (PTuple (PCon "ResourceBusy") (PCon "ResourceBusy")) () (EVar "True")) (arm (PTuple (PCon "TooManyOpenFiles") (PCon "TooManyOpenFiles")) () (EVar "True")) (arm (PTuple (PCon "Unsupported") (PCon "Unsupported")) () (EVar "True")) (arm (PTuple (PCon "Other") (PCon "Other")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Kind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotFound") () (ELit (LString "NotFound"))) (arm (PCon "PermissionDenied") () (ELit (LString "PermissionDenied"))) (arm (PCon "NotCapable") () (ELit (LString "NotCapable"))) (arm (PCon "AlreadyExists") () (ELit (LString "AlreadyExists"))) (arm (PCon "NotADirectory") () (ELit (LString "NotADirectory"))) (arm (PCon "IsADirectory") () (ELit (LString "IsADirectory"))) (arm (PCon "DirectoryNotEmpty") () (ELit (LString "DirectoryNotEmpty"))) (arm (PCon "InvalidInput") () (ELit (LString "InvalidInput"))) (arm (PCon "InvalidData") () (ELit (LString "InvalidData"))) (arm (PCon "Closed") () (ELit (LString "Closed"))) (arm (PCon "TimedOut") () (ELit (LString "TimedOut"))) (arm (PCon "WouldBlock") () (ELit (LString "WouldBlock"))) (arm (PCon "Interrupted") () (ELit (LString "Interrupted"))) (arm (PCon "ConnectionRefused") () (ELit (LString "ConnectionRefused"))) (arm (PCon "ConnectionReset") () (ELit (LString "ConnectionReset"))) (arm (PCon "ConnectionAborted") () (ELit (LString "ConnectionAborted"))) (arm (PCon "NotConnected") () (ELit (LString "NotConnected"))) (arm (PCon "BrokenPipe") () (ELit (LString "BrokenPipe"))) (arm (PCon "AddressInUse") () (ELit (LString "AddressInUse"))) (arm (PCon "AddressNotAvailable") () (ELit (LString "AddressNotAvailable"))) (arm (PCon "HostNotFound") () (ELit (LString "HostNotFound"))) (arm (PCon "HostUnreachable") () (ELit (LString "HostUnreachable"))) (arm (PCon "NetworkUnreachable") () (ELit (LString "NetworkUnreachable"))) (arm (PCon "StorageFull") () (ELit (LString "StorageFull"))) (arm (PCon "ReadOnlyFilesystem") () (ELit (LString "ReadOnlyFilesystem"))) (arm (PCon "CrossesDevices") () (ELit (LString "CrossesDevices"))) (arm (PCon "ResourceBusy") () (ELit (LString "ResourceBusy"))) (arm (PCon "TooManyOpenFiles") () (ELit (LString "TooManyOpenFiles"))) (arm (PCon "Unsupported") () (ELit (LString "Unsupported"))) (arm (PCon "Other") () (ELit (LString "Other")))))))
(DData Public "IoError" () ((variant "IoError" (ConNamed (field "kind" (TyCon "Kind")) (field "code" (TyCon "String")) (field "subject" (TyApp (TyCon "Option") (TyCon "String"))) (field "message" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "IoError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "IoError" ((rf "kind" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "subject" (PVar "$der$a2")) (rf "message" (PVar "$der$a3"))) false) (PRec "IoError" ((rf "kind" (PVar "$der$b0")) (rf "code" (PVar "$der$b1")) (rf "subject" (PVar "$der$b2")) (rf "message" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "IoError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "IoError" ((rf "kind" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "subject" (PVar "$der$a2")) (rf "message" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "IoError {")) (ELit (LString " kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", code = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", subject = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DImpl true "Display" ((TyCon "IoError")) () ((im "display" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "subject") (arm (PCon "Some" (PVar "subject")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "subject")) (EFieldAccess (EVar "e") "message"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "message"))) (ELit (LString "")))) (arm PWild () (EFieldAccess (EVar "e") "message"))))))
(DTypeSig true "new" (TyFun (TyCon "Kind") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "new" ((PVar "kind") (PVar "message")) (ERecordCreate "IoError" ((fa "kind" (EVar "kind")) (fa "code" (EApp (EVar "tokenOf") (EVar "kind"))) (fa "subject" (EVar "None")) (fa "message" (EVar "message")))))
(DTypeSig true "newAt" (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "newAt" ((PVar "subject") (PVar "kind") (PVar "message")) (ERecordUpdate (EApp (EApp (EVar "new") (EVar "kind")) (EVar "message")) ((fa "subject" (EApp (EVar "Some") (EVar "subject"))))))
(DTypeSig true "fromHostText" (TyFun (TyCon "String") (TyCon "IoError")))
(DFunDef false "fromHostText" ((PVar "text")) (EMatch (EApp (EVar "splitToken") (EVar "text")) (arm (PTuple (PVar "code") (PVar "message")) () (ERecordCreate "IoError" ((fa "kind" (EApp (EVar "kindOf") (EVar "code"))) (fa "code" (EVar "code")) (fa "subject" (EVar "None")) (fa "message" (EVar "message")))))))
(DTypeSig true "fromHostTextAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "fromHostTextAt" ((PVar "subject") (PVar "text")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "fromHostText") (EVar "text"))) (DoExpr (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "subject"))) (fa "message" (EApp (EApp (EVar "withoutSubject") (EVar "subject")) (EFieldAccess (EVar "e") "message"))))))))
(DTypeSig true "toHostText" (TyFun (TyCon "IoError") (TyCon "String")))
(DFunDef false "toHostText" ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "code") (ELit (LString "EUNKNOWN"))) (EApp (EMethodRef "display") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))))
(DTypeSig true "kindOf" (TyFun (TyCon "String") (TyCon "Kind")))
(DFunDef false "kindOf" ((PLit (LString "ENOENT"))) (EVar "NotFound"))
(DFunDef false "kindOf" ((PLit (LString "EACCES"))) (EVar "PermissionDenied"))
(DFunDef false "kindOf" ((PLit (LString "EPERM"))) (EVar "PermissionDenied"))
(DFunDef false "kindOf" ((PLit (LString "ENOTCAPABLE"))) (EVar "NotCapable"))
(DFunDef false "kindOf" ((PLit (LString "EEXIST"))) (EVar "AlreadyExists"))
(DFunDef false "kindOf" ((PLit (LString "ENOTDIR"))) (EVar "NotADirectory"))
(DFunDef false "kindOf" ((PLit (LString "EISDIR"))) (EVar "IsADirectory"))
(DFunDef false "kindOf" ((PLit (LString "ENOTEMPTY"))) (EVar "DirectoryNotEmpty"))
(DFunDef false "kindOf" ((PLit (LString "EINVAL"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "ENAMETOOLONG"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "E2BIG"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "EOVERFLOW"))) (EVar "InvalidInput"))
(DFunDef false "kindOf" ((PLit (LString "EILSEQ"))) (EVar "InvalidData"))
(DFunDef false "kindOf" ((PLit (LString "EBADF"))) (EVar "Closed"))
(DFunDef false "kindOf" ((PLit (LString "ETIMEDOUT"))) (EVar "TimedOut"))
(DFunDef false "kindOf" ((PLit (LString "EAGAIN"))) (EVar "WouldBlock"))
(DFunDef false "kindOf" ((PLit (LString "EWOULDBLOCK"))) (EVar "WouldBlock"))
(DFunDef false "kindOf" ((PLit (LString "EINPROGRESS"))) (EVar "WouldBlock"))
(DFunDef false "kindOf" ((PLit (LString "EINTR"))) (EVar "Interrupted"))
(DFunDef false "kindOf" ((PLit (LString "ECONNREFUSED"))) (EVar "ConnectionRefused"))
(DFunDef false "kindOf" ((PLit (LString "ECONNRESET"))) (EVar "ConnectionReset"))
(DFunDef false "kindOf" ((PLit (LString "ECONNABORTED"))) (EVar "ConnectionAborted"))
(DFunDef false "kindOf" ((PLit (LString "ENOTCONN"))) (EVar "NotConnected"))
(DFunDef false "kindOf" ((PLit (LString "EPIPE"))) (EVar "BrokenPipe"))
(DFunDef false "kindOf" ((PLit (LString "EADDRINUSE"))) (EVar "AddressInUse"))
(DFunDef false "kindOf" ((PLit (LString "EADDRNOTAVAIL"))) (EVar "AddressNotAvailable"))
(DFunDef false "kindOf" ((PLit (LString "EAI_NONAME"))) (EVar "HostNotFound"))
(DFunDef false "kindOf" ((PLit (LString "EAI_NODATA"))) (EVar "HostNotFound"))
(DFunDef false "kindOf" ((PLit (LString "EHOSTUNREACH"))) (EVar "HostUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "EHOSTDOWN"))) (EVar "HostUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "ENETUNREACH"))) (EVar "NetworkUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "ENETDOWN"))) (EVar "NetworkUnreachable"))
(DFunDef false "kindOf" ((PLit (LString "ENOSPC"))) (EVar "StorageFull"))
(DFunDef false "kindOf" ((PLit (LString "EDQUOT"))) (EVar "StorageFull"))
(DFunDef false "kindOf" ((PLit (LString "EROFS"))) (EVar "ReadOnlyFilesystem"))
(DFunDef false "kindOf" ((PLit (LString "EXDEV"))) (EVar "CrossesDevices"))
(DFunDef false "kindOf" ((PLit (LString "EBUSY"))) (EVar "ResourceBusy"))
(DFunDef false "kindOf" ((PLit (LString "EMFILE"))) (EVar "TooManyOpenFiles"))
(DFunDef false "kindOf" ((PLit (LString "ENFILE"))) (EVar "TooManyOpenFiles"))
(DFunDef false "kindOf" ((PLit (LString "ENOSYS"))) (EVar "Unsupported"))
(DFunDef false "kindOf" ((PLit (LString "ENOTSUP"))) (EVar "Unsupported"))
(DFunDef false "kindOf" ((PLit (LString "EOPNOTSUPP"))) (EVar "Unsupported"))
(DFunDef false "kindOf" (PWild) (EVar "Other"))
(DTypeSig false "tokenOf" (TyFun (TyCon "Kind") (TyCon "String")))
(DFunDef false "tokenOf" ((PCon "NotFound")) (ELit (LString "ENOENT")))
(DFunDef false "tokenOf" ((PCon "PermissionDenied")) (ELit (LString "EACCES")))
(DFunDef false "tokenOf" ((PCon "NotCapable")) (ELit (LString "ENOTCAPABLE")))
(DFunDef false "tokenOf" ((PCon "AlreadyExists")) (ELit (LString "EEXIST")))
(DFunDef false "tokenOf" ((PCon "NotADirectory")) (ELit (LString "ENOTDIR")))
(DFunDef false "tokenOf" ((PCon "IsADirectory")) (ELit (LString "EISDIR")))
(DFunDef false "tokenOf" ((PCon "DirectoryNotEmpty")) (ELit (LString "ENOTEMPTY")))
(DFunDef false "tokenOf" ((PCon "InvalidInput")) (ELit (LString "EINVAL")))
(DFunDef false "tokenOf" ((PCon "InvalidData")) (ELit (LString "EILSEQ")))
(DFunDef false "tokenOf" ((PCon "Closed")) (ELit (LString "EBADF")))
(DFunDef false "tokenOf" ((PCon "TimedOut")) (ELit (LString "ETIMEDOUT")))
(DFunDef false "tokenOf" ((PCon "WouldBlock")) (ELit (LString "EAGAIN")))
(DFunDef false "tokenOf" ((PCon "Interrupted")) (ELit (LString "EINTR")))
(DFunDef false "tokenOf" ((PCon "ConnectionRefused")) (ELit (LString "ECONNREFUSED")))
(DFunDef false "tokenOf" ((PCon "ConnectionReset")) (ELit (LString "ECONNRESET")))
(DFunDef false "tokenOf" ((PCon "ConnectionAborted")) (ELit (LString "ECONNABORTED")))
(DFunDef false "tokenOf" ((PCon "NotConnected")) (ELit (LString "ENOTCONN")))
(DFunDef false "tokenOf" ((PCon "BrokenPipe")) (ELit (LString "EPIPE")))
(DFunDef false "tokenOf" ((PCon "AddressInUse")) (ELit (LString "EADDRINUSE")))
(DFunDef false "tokenOf" ((PCon "AddressNotAvailable")) (ELit (LString "EADDRNOTAVAIL")))
(DFunDef false "tokenOf" ((PCon "HostNotFound")) (ELit (LString "EAI_NONAME")))
(DFunDef false "tokenOf" ((PCon "HostUnreachable")) (ELit (LString "EHOSTUNREACH")))
(DFunDef false "tokenOf" ((PCon "NetworkUnreachable")) (ELit (LString "ENETUNREACH")))
(DFunDef false "tokenOf" ((PCon "StorageFull")) (ELit (LString "ENOSPC")))
(DFunDef false "tokenOf" ((PCon "ReadOnlyFilesystem")) (ELit (LString "EROFS")))
(DFunDef false "tokenOf" ((PCon "CrossesDevices")) (ELit (LString "EXDEV")))
(DFunDef false "tokenOf" ((PCon "ResourceBusy")) (ELit (LString "EBUSY")))
(DFunDef false "tokenOf" ((PCon "TooManyOpenFiles")) (ELit (LString "EMFILE")))
(DFunDef false "tokenOf" ((PCon "Unsupported")) (ELit (LString "ENOSYS")))
(DFunDef false "tokenOf" ((PCon "Other")) (ELit (LString "EUNKNOWN")))
(DTypeSig false "splitToken" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitToken" ((PVar "text")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ": "))) (EVar "text")) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EVar "isToken") (EApp (EApp (EVar "take") (EVar "i")) (EVar "text"))))) (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "text")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "text")))) (arm PWild () (ETuple (ELit (LString "EUNKNOWN")) (EVar "text")))))
(DTypeSig false "isToken" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isToken" ((PVar "word")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "E"))) (EVar "word")) (arm (PCon "Some" (PVar "rest")) () (EBinOp "&&" (EBinOp "/=" (EVar "rest") (ELit (LString ""))) (EApp (EApp (EDictApp "all") (EVar "isTokenChar")) (EApp (EVar "toChars") (EVar "rest"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isTokenChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isTokenChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUpperAscii") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "withoutSubject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withoutSubject" ((PVar "subject") (PVar "message")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": ")))) (EVar "message")) (arm (PCon "Some" (PVar "rest")) () (EVar "rest")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stripSuffix") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "'")))) (EVar "message")) (arm (PCon "Some" (PVar "head")) () (EApp (EApp (EVar "optionOr") (EVar "message")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "take") (EVar "i")) (EVar "head")))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString ", "))) (EVar "head"))))) (arm (PCon "None") () (EVar "message"))))))
