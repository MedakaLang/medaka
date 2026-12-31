# META
source_lines=575
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/index_entry.mdk — what the symbol index keeps of one file, and that
-- as bytes.
--
-- `tools/agent_symbols.mdk` builds its index a file at a time and keeps each file's
-- part, `Held` and `Extra`, to use again while the file's text and the answers the
-- other files gave it are the same.  An entry is that part written out, so that a
-- later process can start from it.
--
-- An entry says what it is of before it says anything else: the format, the
-- [scope] its writer gave it, the file's path and the digest of the text it was
-- made from.  `decodeEntry` gives None unless all four are what the caller has, and
-- unless the bytes after them are an entry to the last one.  The last bytes of an
-- entry are the SHA-256 of those before them, so bytes that changed where they
-- were kept are no entry either.

import bytes as Bytes
import crypto.sha256_fast as Sha256Fast
import frontend.ast.{Loc(..)}
import hash_map.{HashMap, insertInPlace as hmSet, keys as hmKeys, new as hmNew}
import tools.index_wire.{
  Reader, Writer, failed, finished, getBool, getInt, getList, getNatural,
  getOption, getText, newReaderBelow, newWriter, putBool, putInt, putList,
  putNatural, putOption, putText, refuse, writtenBelow
}
import tools.packed_index.{FilePack, getPack, putPack}
import tools.refindex_context.{
  Answer(..), NameRow(..), ScopeRead(..), ScopeWrite(..)
}
import tools.refindex_data.{DeclForm(..), Declared(..), ImplSite(..)}
import tools.refindex_held.{Held(..), Indexed(..)}
import tools.source_tokens.{Tok(..)}

-- A use in a file of a name that no source declares, by namespace and name.
public export data ExternalUse = ExternalUse {
  xuNs : String,
  xuName : String,
  xuPath : String,
  xuLoc : Loc,
}

-- What one file gave a build.  [exWritten], [exLeft] and [exExampleLines] are of a
-- project file: its imports as written, its identifiers that nothing accounts for, and
-- the lines its doctests' expressions are on.  [exBelow] is `linesBelow` of it.
-- [exPack] is what the index recorded of it, and the rest are the index's smaller
-- tables: [exDeclared] in source order, [exImpls] newest first, and in [exExternal]
-- each use of a name that no source declares.
--
-- [exSite] is what the set of files made of the file, and [exAsked] each module an
-- import of it was looked up by, as written, with the module and file found;
-- [exEntry] says whether it was searched for as a program's or a test's imports are.
-- What is kept of a file holds while these are as they were.
public export data Extra = Extra {
  exSite : String,
  exEntry : Bool,
  exAsked : List (String, Option String),
  exWritten : Option (List (List String)),
  exBelow : Option (List (Int, Int)),
  exLeft : Option (List Tok),
  exExampleLines : Option (HashMap Int Unit),
  exPack : FilePack,
  exDeclared : List Declared,
  exImpls : List ImplSite,
  exModules : List (String, List String),
  exAliases : List (String, String),
  exRenames : List (String, List String),
  exExternal : List ExternalUse,
}

-- The first number of an entry.  It changes with what an entry holds or how the
-- bytes say it, so no reader takes an entry of another shape.
formatMark : Int
formatMark = 20261225

-- The last number of an entry.
endMark : Int
endMark = 7

-- # An entry

-- The entry of the file [path] for the scope [scope], or None when one of its
-- texts cannot be written: a path or a name with a line break in it.  With a
-- directory [top] the paths below it are written for any checkout to read as its
-- own (`tools/index_wire.mdk`, `writtenBelow`); with an empty one they are as they
-- are.
export
encodeEntry : String -> String -> String -> Held -> Extra -> Option Bytes.Bytes
encodeEntry top scope path held extra =
  let w = newWriter ()
  putNatural formatMark w
  putText scope w
  putText path w
  putText held.hdText w
  putText held.hdKey w
  putIndexed held.hdIndexed w
  putExtra extra w
  putNatural endMark w
  map (body => Bytes.concat [body, Sha256Fast.digest body]) (writtenBelow top w)

-- The bytes of a SHA-256.
sealSize : Int
sealSize = 32

-- What `encodeEntry` wrote for the scope [scope] of a text whose digest is [text],
-- in the file that is [path] below this reader's [top], from [bytes]; None for any
-- other bytes.
export
decodeEntry : String ->
  String ->
  String ->
  String ->
  Bytes.Bytes ->
  Option (Held, Extra)
decodeEntry top scope path text bytes =
  let (body, seal) = Bytes.splitAt (Bytes.length bytes - sealSize) bytes
  let r = newReaderBelow top body
  if Bytes.length bytes < sealSize
    || Sha256Fast.digest body /= seal
    || getNatural r /= formatMark
    || getText r /= scope
    || getText r /= path
    || getText r /= text then
    None
  else
    let key = getText r
    let indexed = getIndexed r
    let extra = getExtra r
    let last = getNatural r
    if last == endMark && finished r then
      map
        (e => (Held { hdText = text, hdKey = key, hdIndexed = indexed }, e))
        extra
    else
      None

-- # What the index kept

putIndexed : Indexed -> Writer -> Unit
putIndexed indexed w =
  putList putText indexed.ixImports w
  putList putScopeWrite indexed.ixScope w
  putList
    ((read, answer) w' =>
      putScopeRead read w'
      putAnswer answer w')
    indexed.ixReads
    w

getIndexed : Reader -> Indexed
getIndexed r =
  let imports = getList getText r
  let scope = getList getScopeWrite r
  let reads =
    getList
      (r' =>
        let read = getScopeRead r'
        let answer = getAnswer r'
        (read, answer))
      r
  Indexed { ixImports = imports, ixScope = scope, ixReads = reads }

putScopeWrite : ScopeWrite -> Writer -> Unit
putScopeWrite (TypeCtors ty ctors) w =
  putNatural 0 w
  putText ty w
  putList putText ctors w
putScopeWrite (InterfaceMethods iface methods) w =
  putNatural 1 w
  putText iface w
  putList putTextPair methods w
putScopeWrite (RecordCtor key) w =
  putNatural 2 w
  putText key w
putScopeWrite (EffectLabel a b c) w =
  putNatural 3 w
  putText a w
  putText b w
  putText c w
putScopeWrite (TypeOrigin slot key) w =
  putNatural 4 w
  putText slot w
  putText key w
putScopeWrite (Origin hidden slot key) w =
  putNatural 5 w
  putBool hidden w
  putText slot w
  putText key w
putScopeWrite (Member hidden a b c d) w =
  putNatural 6 w
  putBool hidden w
  putText a w
  putText b w
  putText c w
  putText d w

getScopeWrite : Reader -> ScopeWrite
getScopeWrite r = match getNatural r
  0 =>
    let ty = getText r
    TypeCtors ty (getList getText r)
  1 =>
    let iface = getText r
    InterfaceMethods iface (getList getTextPair r)
  2 => RecordCtor (getText r)
  3 =>
    let a = getText r
    let b = getText r
    let c = getText r
    EffectLabel a b c
  4 =>
    let slot = getText r
    let key = getText r
    TypeOrigin slot key
  5 =>
    let hidden = getBool r
    let slot = getText r
    let key = getText r
    Origin hidden slot key
  6 =>
    let hidden = getBool r
    let a = getText r
    let b = getText r
    let c = getText r
    let d = getText r
    Member hidden a b c d
  _ =>
    refuse r
    RecordCtor ""

putScopeRead : ScopeRead -> Writer -> Unit
putScopeRead (ReadOrigin hidden slot) w =
  putNatural (if hidden then 1 else 0) w
  putText slot w
putScopeRead (ReadMembers hidden mid) w =
  putNatural (if hidden then 3 else 2) w
  putText mid w
putScopeRead (ReadLabels mid) w =
  putNatural 4 w
  putText mid w
putScopeRead (ReadTypes slot) w =
  putNatural 5 w
  putText slot w
putScopeRead (ReadCtors key) w =
  putNatural 6 w
  putText key w
putScopeRead (ReadMethods key) w =
  putNatural 7 w
  putText key w
putScopeRead (ReadRecord key) w =
  putNatural 8 w
  putText key w

getScopeRead : Reader -> ScopeRead
getScopeRead r =
  let tag = getNatural r
  let text = getText r
  match tag
    0 => ReadOrigin False text
    1 => ReadOrigin True text
    2 => ReadMembers False text
    3 => ReadMembers True text
    4 => ReadLabels text
    5 => ReadTypes text
    6 => ReadCtors text
    7 => ReadMethods text
    8 => ReadRecord text
    _ =>
      refuse r
      ReadRecord ""

putAnswer : Answer -> Writer -> Unit
putAnswer (GotKey key) w =
  putNatural 0 w
  putOption putText key w
putAnswer (GotRows rows) w =
  putNatural 1 w
  putList
    (row w' =>
      putText row.ns w'
      putText row.name w'
      putText row.key w')
    rows
    w
putAnswer (GotPairs pairs) w =
  putNatural 2 w
  putList putTextPair pairs w
putAnswer (GotNames names) w =
  putNatural 3 w
  putList putText names w
putAnswer (GotFlag flag) w =
  putNatural 4 w
  putBool flag w

getAnswer : Reader -> Answer
getAnswer r = match getNatural r
  0 => GotKey (getOption getText r)
  1 =>
    GotRows
      (getList
        (r' =>
          let ns = getText r'
          let name = getText r'
          let key = getText r'
          NameRow { ns, name, key })
        r)
  2 => GotPairs (getList getTextPair r)
  3 => GotNames (getList getText r)
  4 => GotFlag (getBool r)
  _ =>
    refuse r
    GotFlag False

-- # What the file gave beside it

putExtra : Extra -> Writer -> Unit
putExtra extra w =
  putText extra.exSite w
  putBool extra.exEntry w
  putList (putKeyed (putOption putText)) extra.exAsked w
  putOption (putList (putList putText)) extra.exWritten w
  putOption (putList putIntPair) extra.exBelow w
  putOption (putList putTok) extra.exLeft w
  putOption
    (lines w' => putList putInt (hmKeys lines) w')
    extra.exExampleLines
    w
  putPack extra.exPack w
  putList putDeclared extra.exDeclared w
  putList putImpl extra.exImpls w
  putList (putKeyed (putList putText)) extra.exModules w
  putList putTextPair extra.exAliases w
  putList (putKeyed (putList putText)) extra.exRenames w
  putList putExternal extra.exExternal w

getExtra : Reader -> Option Extra
getExtra r =
  let site = getText r
  let entry = getBool r
  let asked = getList (getKeyed (getOption getText)) r
  let spellings = getOption (getList (getList getText)) r
  let below = getOption (getList getIntPair) r
  let left = getOption (getList getTok) r
  let exampleLines = getOption (r' => lineSet (getList getInt r')) r
  let pack = getPack r
  let declared = getList getDeclared r
  let impls = getList getImpl r
  let modules = getList (getKeyed (getList getText)) r
  let aliases = getList getTextPair r
  let renames = getList (getKeyed (getList getText)) r
  let external = getList getExternal r
  if failed r then
    None
  else
    map
      (p => Extra {
        exSite = site,
        exEntry = entry,
        exAsked = asked,
        exWritten = spellings,
        exBelow = below,
        exLeft = left,
        exExampleLines = exampleLines,
        exPack = p,
        exDeclared = declared,
        exImpls = impls,
        exModules = modules,
        exAliases = aliases,
        exRenames = renames,
        exExternal = external,
      })
      pack

lineSet : List Int -> HashMap Int Unit
lineSet lines =
  let held = hmNew ()
  each (line => hmSet line () held) lines
  held

putDeclared : Declared -> Writer -> Unit
putDeclared d w =
  putText d.dcKey w
  putText d.dcNs w
  putText d.dcName w
  putText d.dcModule w
  putOption putText d.dcOwner w
  putText d.dcUri w
  putLoc d.dcLoc w
  putBool d.dcExact w
  putBool d.dcPublic w
  putNatural (formNumber d.dcForm) w
  putInt d.dcFirst w
  putInt d.dcLast w

getDeclared : Reader -> Declared
getDeclared r =
  let key = getText r
  let ns = getText r
  let name = getText r
  let mid = getText r
  let owner = getOption getText r
  let uri = getText r
  let loc = getLoc r
  let exact = getBool r
  let isPublic = getBool r
  let form = getForm r
  let first = getInt r
  let last = getInt r
  Declared {
    dcKey = key,
    dcNs = ns,
    dcName = name,
    dcModule = mid,
    dcOwner = owner,
    dcUri = uri,
    dcLoc = loc,
    dcExact = exact,
    dcPublic = isPublic,
    dcForm = form,
    dcFirst = first,
    dcLast = last,
  }

formNumber : DeclForm -> Int
formNumber FormSignature = 0
formNumber FormInterface = 1
formNumber FormPlain = 2

getForm : Reader -> DeclForm
getForm r = match getNatural r
  0 => FormSignature
  1 => FormInterface
  2 => FormPlain
  _ =>
    refuse r
    FormPlain

putImpl : ImplSite -> Writer -> Unit
putImpl site w =
  putText site.isIface w
  putList putText site.isTypes w
  putText site.isUri w
  putLoc site.isLoc w
  putList (putKeyed putLoc) site.isMethods w
  putBool site.isDerived w
  putInt site.isFirst w
  putInt site.isLast w

getImpl : Reader -> ImplSite
getImpl r =
  let iface = getText r
  let types = getList getText r
  let uri = getText r
  let loc = getLoc r
  let methods = getList (getKeyed getLoc) r
  let derived = getBool r
  let first = getInt r
  let last = getInt r
  ImplSite {
    isIface = iface,
    isTypes = types,
    isUri = uri,
    isLoc = loc,
    isMethods = methods,
    isDerived = derived,
    isFirst = first,
    isLast = last,
  }

putExternal : ExternalUse -> Writer -> Unit
putExternal use w =
  putText use.xuNs w
  putText use.xuName w
  putText use.xuPath w
  putLoc use.xuLoc w

getExternal : Reader -> ExternalUse
getExternal r =
  let ns = getText r
  let name = getText r
  let path = getText r
  let loc = getLoc r
  ExternalUse { xuNs = ns, xuName = name, xuPath = path, xuLoc = loc }

-- The eight marks of a token are one number, the first the lowest bit.
putTok : Tok -> Writer -> Unit
putTok t w =
  putText t.tkText w
  putLoc t.tkLoc w
  putNatural
    (bits [
      t.tkQualifier,
      t.tkAfterDot,
      t.tkLabel,
      t.tkAfterEqual,
      t.tkBeforeEqual,
      t.tkBraced,
      t.tkInBrace,
      t.tkPath,
    ])
    w

getTok : Reader -> Tok
getTok r =
  let text = getText r
  let loc = getLoc r
  let marks = getNatural r
  let mark i = bitAnd (shiftRight marks i) 1 == 1
  if marks >= 256 then refuse r
  Tok {
    tkText = text,
    tkLoc = loc,
    tkQualifier = mark 0,
    tkAfterDot = mark 1,
    tkLabel = mark 2,
    tkAfterEqual = mark 3,
    tkBeforeEqual = mark 4,
    tkBraced = mark 5,
    tkInBrace = mark 6,
    tkPath = mark 7,
  }

bits : List Bool -> Int
bits [] = 0
bits (b :: rest) = (if b then 1 else 0) + 2 * bits rest

-- # The parts

putLoc : Loc -> Writer -> Unit
putLoc (Loc file line col endLine endCol) w =
  putText file w
  putInt line w
  putInt col w
  putInt endLine w
  putInt endCol w

getLoc : Reader -> Loc
getLoc r =
  let file = getText r
  let line = getInt r
  let col = getInt r
  let endLine = getInt r
  let endCol = getInt r
  Loc file line col endLine endCol

putTextPair : (String, String) -> Writer -> Unit
putTextPair (a, b) w =
  putText a w
  putText b w

getTextPair : Reader -> (String, String)
getTextPair r =
  let a = getText r
  let b = getText r
  (a, b)

putIntPair : (Int, Int) -> Writer -> Unit
putIntPair (a, b) w =
  putInt a w
  putInt b w

getIntPair : Reader -> (Int, Int)
getIntPair r =
  let a = getInt r
  let b = getInt r
  (a, b)

putKeyed : (a -> Writer -> Unit) -> (String, a) -> Writer -> Unit
putKeyed put (key, item) w =
  putText key w
  put item w

getKeyed : (Reader -> a) -> Reader -> (String, a)
getKeyed get r =
  let key = getText r
  let item = get r
  (key, item)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("tools" "index_wire") ((mem "Reader" false) (mem "Writer" false) (mem "failed" false) (mem "finished" false) (mem "getBool" false) (mem "getInt" false) (mem "getList" false) (mem "getNatural" false) (mem "getOption" false) (mem "getText" false) (mem "newReaderBelow" false) (mem "newWriter" false) (mem "putBool" false) (mem "putInt" false) (mem "putList" false) (mem "putNatural" false) (mem "putOption" false) (mem "putText" false) (mem "refuse" false) (mem "writtenBelow" false))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "FilePack" false) (mem "getPack" false) (mem "putPack" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Answer" true) (mem "NameRow" true) (mem "ScopeRead" true) (mem "ScopeWrite" true))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "DeclForm" true) (mem "Declared" true) (mem "ImplSite" true))))
(DUse false (UseGroup ("tools" "refindex_held") ((mem "Held" true) (mem "Indexed" true))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DData Public "ExternalUse" () ((variant "ExternalUse" (ConNamed (field "xuNs" (TyCon "String")) (field "xuName" (TyCon "String")) (field "xuPath" (TyCon "String")) (field "xuLoc" (TyCon "Loc"))))) ())
(DData Public "Extra" () ((variant "Extra" (ConNamed (field "exSite" (TyCon "String")) (field "exEntry" (TyCon "Bool")) (field "exAsked" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))) (field "exWritten" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (field "exBelow" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "exLeft" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Tok")))) (field "exExampleLines" (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit")))) (field "exPack" (TyCon "FilePack")) (field "exDeclared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "exImpls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "exModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "exAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "exRenames" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "exExternal" (TyApp (TyCon "List") (TyCon "ExternalUse")))))) ())
(DTypeSig false "formatMark" (TyCon "Int"))
(DFunDef false "formatMark" () (ELit (LInt 20261225)))
(DTypeSig false "endMark" (TyCon "Int"))
(DFunDef false "endMark" () (ELit (LInt 7)))
(DTypeSig true "encodeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyFun (TyCon "Extra") (TyApp (TyCon "Option") (TyCon "Bytes.Bytes"))))))))
(DFunDef false "encodeEntry" ((PVar "top") (PVar "scope") (PVar "path") (PVar "held") (PVar "extra")) (EBlock (DoLet false false (PVar "w") (EApp (EVar "newWriter") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "formatMark")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "scope")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "path")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "held") "hdText")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "held") "hdKey")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putIndexed") (EFieldAccess (EVar "held") "hdIndexed")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putExtra") (EVar "extra")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "endMark")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "body")) (EApp (EVar "Bytes.concat") (EListLit (EVar "body") (EApp (EVar "Sha256Fast.digest") (EVar "body")))))) (EApp (EApp (EVar "writtenBelow") (EVar "top")) (EVar "w"))))))
(DTypeSig false "sealSize" (TyCon "Int"))
(DFunDef false "sealSize" () (ELit (LInt 32)))
(DTypeSig true "decodeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bytes.Bytes") (TyApp (TyCon "Option") (TyTuple (TyCon "Held") (TyCon "Extra")))))))))
(DFunDef false "decodeEntry" ((PVar "top") (PVar "scope") (PVar "path") (PVar "text") (PVar "bytes")) (EBlock (DoLet false false (PTuple (PVar "body") (PVar "seal")) (EApp (EApp (EVar "Bytes.splitAt") (EBinOp "-" (EApp (EVar "Bytes.length") (EVar "bytes")) (EVar "sealSize"))) (EVar "bytes"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "newReaderBelow") (EVar "top")) (EVar "body"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EApp (EVar "Bytes.length") (EVar "bytes")) (EVar "sealSize")) (EBinOp "/=" (EApp (EVar "Sha256Fast.digest") (EVar "body")) (EVar "seal"))) (EBinOp "/=" (EApp (EVar "getNatural") (EVar "r")) (EVar "formatMark"))) (EBinOp "/=" (EApp (EVar "getText") (EVar "r")) (EVar "scope"))) (EBinOp "/=" (EApp (EVar "getText") (EVar "r")) (EVar "path"))) (EBinOp "/=" (EApp (EVar "getText") (EVar "r")) (EVar "text"))) (EVar "None") (EBlock (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "indexed") (EApp (EVar "getIndexed") (EVar "r"))) (DoLet false false (PVar "extra") (EApp (EVar "getExtra") (EVar "r"))) (DoLet false false (PVar "last") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "last") (EVar "endMark")) (EApp (EVar "finished") (EVar "r"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (ERecordCreate "Held" ((fa "hdText" (EVar "text")) (fa "hdKey" (EVar "key")) (fa "hdIndexed" (EVar "indexed")))) (EVar "e")))) (EVar "extra")) (EVar "None"))))))))
(DTypeSig false "putIndexed" (TyFun (TyCon "Indexed") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putIndexed" ((PVar "indexed") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EFieldAccess (EVar "indexed") "ixImports")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putScopeWrite")) (EFieldAccess (EVar "indexed") "ixScope")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (ELam ((PTuple (PVar "read") (PVar "answer")) (PVar "w'")) (EBlock (DoExpr (EApp (EApp (EVar "putScopeRead") (EVar "read")) (EVar "w'"))) (DoExpr (EApp (EApp (EVar "putAnswer") (EVar "answer")) (EVar "w'")))))) (EFieldAccess (EVar "indexed") "ixReads")) (EVar "w")))))
(DTypeSig false "getIndexed" (TyFun (TyCon "Reader") (TyCon "Indexed")))
(DFunDef false "getIndexed" ((PVar "r")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "getList") (EVar "getScopeWrite")) (EVar "r"))) (DoLet false false (PVar "reads") (EApp (EApp (EVar "getList") (ELam ((PVar "r'")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "getScopeRead") (EVar "r'"))) (DoLet false false (PVar "answer") (EApp (EVar "getAnswer") (EVar "r'"))) (DoExpr (ETuple (EVar "read") (EVar "answer")))))) (EVar "r"))) (DoExpr (ERecordCreate "Indexed" ((fa "ixImports" (EVar "imports")) (fa "ixScope" (EVar "scope")) (fa "ixReads" (EVar "reads")))))))
(DTypeSig false "putScopeWrite" (TyFun (TyCon "ScopeWrite") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putScopeWrite" ((PCon "TypeCtors" (PVar "ty") (PVar "ctors")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 0))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "ty")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EVar "ctors")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "InterfaceMethods" (PVar "iface") (PVar "methods")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 1))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "iface")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putTextPair")) (EVar "methods")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "RecordCtor" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 2))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "EffectLabel" (PVar "a") (PVar "b") (PVar "c")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 3))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "b")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "c")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "TypeOrigin" (PVar "slot") (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 4))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "Origin" (PVar "hidden") (PVar "slot") (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 5))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EVar "hidden")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "Member" (PVar "hidden") (PVar "a") (PVar "b") (PVar "c") (PVar "d")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 6))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EVar "hidden")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "b")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "c")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "d")) (EVar "w")))))
(DTypeSig false "getScopeWrite" (TyFun (TyCon "Reader") (TyCon "ScopeWrite")))
(DFunDef false "getScopeWrite" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "ty") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TypeCtors") (EVar "ty")) (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r")))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "iface") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EVar "InterfaceMethods") (EVar "iface")) (EApp (EApp (EVar "getList") (EVar "getTextPair")) (EVar "r")))))) (arm (PLit (LInt 2)) () (EApp (EVar "RecordCtor") (EApp (EVar "getText") (EVar "r")))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "EffectLabel") (EVar "a")) (EVar "b")) (EVar "c"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TypeOrigin") (EVar "slot")) (EVar "key"))))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "hidden") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "slot") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "Origin") (EVar "hidden")) (EVar "slot")) (EVar "key"))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "hidden") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "a") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "d") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Member") (EVar "hidden")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d"))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EApp (EVar "RecordCtor") (ELit (LString ""))))))))
(DTypeSig false "putScopeRead" (TyFun (TyCon "ScopeRead") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putScopeRead" ((PCon "ReadOrigin" (PVar "hidden") (PVar "slot")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (EIf (EVar "hidden") (ELit (LInt 1)) (ELit (LInt 0)))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadMembers" (PVar "hidden") (PVar "mid")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (EIf (EVar "hidden") (ELit (LInt 3)) (ELit (LInt 2)))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "mid")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadLabels" (PVar "mid")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 4))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "mid")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadTypes" (PVar "slot")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 5))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadCtors" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 6))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadMethods" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 7))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadRecord" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 8))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DTypeSig false "getScopeRead" (TyFun (TyCon "Reader") (TyCon "ScopeRead")))
(DFunDef false "getScopeRead" ((PVar "r")) (EBlock (DoLet false false (PVar "tag") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false false (PVar "text") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EMatch (EVar "tag") (arm (PLit (LInt 0)) () (EApp (EApp (EVar "ReadOrigin") (EVar "False")) (EVar "text"))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "ReadOrigin") (EVar "True")) (EVar "text"))) (arm (PLit (LInt 2)) () (EApp (EApp (EVar "ReadMembers") (EVar "False")) (EVar "text"))) (arm (PLit (LInt 3)) () (EApp (EApp (EVar "ReadMembers") (EVar "True")) (EVar "text"))) (arm (PLit (LInt 4)) () (EApp (EVar "ReadLabels") (EVar "text"))) (arm (PLit (LInt 5)) () (EApp (EVar "ReadTypes") (EVar "text"))) (arm (PLit (LInt 6)) () (EApp (EVar "ReadCtors") (EVar "text"))) (arm (PLit (LInt 7)) () (EApp (EVar "ReadMethods") (EVar "text"))) (arm (PLit (LInt 8)) () (EApp (EVar "ReadRecord") (EVar "text"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EApp (EVar "ReadRecord") (ELit (LString ""))))))))))
(DTypeSig false "putAnswer" (TyFun (TyCon "Answer") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putAnswer" ((PCon "GotKey" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 0))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EVar "putText")) (EVar "key")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotRows" (PVar "rows")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 1))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (ELam ((PVar "row") (PVar "w'")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "row") "ns")) (EVar "w'"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "row") "name")) (EVar "w'"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "row") "key")) (EVar "w'")))))) (EVar "rows")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotPairs" (PVar "pairs")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 2))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putTextPair")) (EVar "pairs")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotNames" (PVar "names")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 3))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EVar "names")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotFlag" (PVar "flag")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 4))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EVar "flag")) (EVar "w")))))
(DTypeSig false "getAnswer" (TyFun (TyCon "Reader") (TyCon "Answer")))
(DFunDef false "getAnswer" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "GotKey") (EApp (EApp (EVar "getOption") (EVar "getText")) (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "GotRows") (EApp (EApp (EVar "getList") (ELam ((PVar "r'")) (EBlock (DoLet false false (PVar "ns") (EApp (EVar "getText") (EVar "r'"))) (DoLet false false (PVar "name") (EApp (EVar "getText") (EVar "r'"))) (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r'"))) (DoExpr (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "ns") (EVar "name") (EVar "key"))) (TyApp (TyCon "NameRow") (TyVar "_a"))))))) (EVar "r")))) (arm (PLit (LInt 2)) () (EApp (EVar "GotPairs") (EApp (EApp (EVar "getList") (EVar "getTextPair")) (EVar "r")))) (arm (PLit (LInt 3)) () (EApp (EVar "GotNames") (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r")))) (arm (PLit (LInt 4)) () (EApp (EVar "GotFlag") (EApp (EVar "getBool") (EVar "r")))) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EApp (EVar "GotFlag") (EVar "False")))))))
(DTypeSig false "putExtra" (TyFun (TyCon "Extra") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putExtra" ((PVar "extra") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "extra") "exSite")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "extra") "exEntry")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EApp (EVar "putOption") (EVar "putText")))) (EFieldAccess (EVar "extra") "exAsked")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EApp (EVar "putList") (EApp (EVar "putList") (EVar "putText")))) (EFieldAccess (EVar "extra") "exWritten")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EApp (EVar "putList") (EVar "putIntPair"))) (EFieldAccess (EVar "extra") "exBelow")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EApp (EVar "putList") (EVar "putTok"))) (EFieldAccess (EVar "extra") "exLeft")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (ELam ((PVar "lines") (PVar "w'")) (EApp (EApp (EApp (EVar "putList") (EVar "putInt")) (EApp (EVar "hmKeys") (EVar "lines"))) (EVar "w'")))) (EFieldAccess (EVar "extra") "exExampleLines")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putPack") (EFieldAccess (EVar "extra") "exPack")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putDeclared")) (EFieldAccess (EVar "extra") "exDeclared")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putImpl")) (EFieldAccess (EVar "extra") "exImpls")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EApp (EVar "putList") (EVar "putText")))) (EFieldAccess (EVar "extra") "exModules")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putTextPair")) (EFieldAccess (EVar "extra") "exAliases")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EApp (EVar "putList") (EVar "putText")))) (EFieldAccess (EVar "extra") "exRenames")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putExternal")) (EFieldAccess (EVar "extra") "exExternal")) (EVar "w")))))
(DTypeSig false "getExtra" (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyCon "Extra"))))
(DFunDef false "getExtra" ((PVar "r")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "entry") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "asked") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EApp (EVar "getOption") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "spellings") (EApp (EApp (EVar "getOption") (EApp (EVar "getList") (EApp (EVar "getList") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "below") (EApp (EApp (EVar "getOption") (EApp (EVar "getList") (EVar "getIntPair"))) (EVar "r"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "getOption") (EApp (EVar "getList") (EVar "getTok"))) (EVar "r"))) (DoLet false false (PVar "exampleLines") (EApp (EApp (EVar "getOption") (ELam ((PVar "r'")) (EApp (EVar "lineSet") (EApp (EApp (EVar "getList") (EVar "getInt")) (EVar "r'"))))) (EVar "r"))) (DoLet false false (PVar "pack") (EApp (EVar "getPack") (EVar "r"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "getList") (EVar "getDeclared")) (EVar "r"))) (DoLet false false (PVar "impls") (EApp (EApp (EVar "getList") (EVar "getImpl")) (EVar "r"))) (DoLet false false (PVar "modules") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EApp (EVar "getList") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "aliases") (EApp (EApp (EVar "getList") (EVar "getTextPair")) (EVar "r"))) (DoLet false false (PVar "renames") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EApp (EVar "getList") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "external") (EApp (EApp (EVar "getList") (EVar "getExternal")) (EVar "r"))) (DoExpr (EIf (EApp (EVar "failed") (EVar "r")) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ERecordCreate "Extra" ((fa "exSite" (EVar "site")) (fa "exEntry" (EVar "entry")) (fa "exAsked" (EVar "asked")) (fa "exWritten" (EVar "spellings")) (fa "exBelow" (EVar "below")) (fa "exLeft" (EVar "left")) (fa "exExampleLines" (EVar "exampleLines")) (fa "exPack" (EVar "p")) (fa "exDeclared" (EVar "declared")) (fa "exImpls" (EVar "impls")) (fa "exModules" (EVar "modules")) (fa "exAliases" (EVar "aliases")) (fa "exRenames" (EVar "renames")) (fa "exExternal" (EVar "external")))))) (EVar "pack"))))))
(DTypeSig false "lineSet" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "lineSet" ((PVar "lines")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "line")) (EApp (EApp (EApp (EVar "hmSet") (EVar "line")) (ELit LUnit)) (EVar "held")))) (EVar "lines"))) (DoExpr (EVar "held"))))
(DTypeSig false "putDeclared" (TyFun (TyCon "Declared") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putDeclared" ((PVar "d") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcKey")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcNs")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcName")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcModule")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EVar "putText")) (EFieldAccess (EVar "d") "dcOwner")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcUri")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "d") "dcLoc")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "d") "dcExact")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "d") "dcPublic")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putNatural") (EApp (EVar "formNumber") (EFieldAccess (EVar "d") "dcForm"))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "d") "dcFirst")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "d") "dcLast")) (EVar "w")))))
(DTypeSig false "getDeclared" (TyFun (TyCon "Reader") (TyCon "Declared")))
(DFunDef false "getDeclared" ((PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "ns") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "name") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "mid") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "owner") (EApp (EApp (EVar "getOption") (EVar "getText")) (EVar "r"))) (DoLet false false (PVar "uri") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoLet false false (PVar "exact") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "isPublic") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "form") (EApp (EVar "getForm") (EVar "r"))) (DoLet false false (PVar "first") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "last") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (ERecordCreate "Declared" ((fa "dcKey" (EVar "key")) (fa "dcNs" (EVar "ns")) (fa "dcName" (EVar "name")) (fa "dcModule" (EVar "mid")) (fa "dcOwner" (EVar "owner")) (fa "dcUri" (EVar "uri")) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "exact")) (fa "dcPublic" (EVar "isPublic")) (fa "dcForm" (EVar "form")) (fa "dcFirst" (EVar "first")) (fa "dcLast" (EVar "last")))))))
(DTypeSig false "formNumber" (TyFun (TyCon "DeclForm") (TyCon "Int")))
(DFunDef false "formNumber" ((PCon "FormSignature")) (ELit (LInt 0)))
(DFunDef false "formNumber" ((PCon "FormInterface")) (ELit (LInt 1)))
(DFunDef false "formNumber" ((PCon "FormPlain")) (ELit (LInt 2)))
(DTypeSig false "getForm" (TyFun (TyCon "Reader") (TyCon "DeclForm")))
(DFunDef false "getForm" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "FormSignature")) (arm (PLit (LInt 1)) () (EVar "FormInterface")) (arm (PLit (LInt 2)) () (EVar "FormPlain")) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EVar "FormPlain"))))))
(DTypeSig false "putImpl" (TyFun (TyCon "ImplSite") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putImpl" ((PVar "site") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "site") "isIface")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EFieldAccess (EVar "site") "isTypes")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "site") "isUri")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "site") "isLoc")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EVar "putLoc"))) (EFieldAccess (EVar "site") "isMethods")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "site") "isDerived")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "site") "isFirst")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "site") "isLast")) (EVar "w")))))
(DTypeSig false "getImpl" (TyFun (TyCon "Reader") (TyCon "ImplSite")))
(DFunDef false "getImpl" ((PVar "r")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r"))) (DoLet false false (PVar "uri") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoLet false false (PVar "methods") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EVar "getLoc"))) (EVar "r"))) (DoLet false false (PVar "derived") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "first") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "last") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (ERecordCreate "ImplSite" ((fa "isIface" (EVar "iface")) (fa "isTypes" (EVar "types")) (fa "isUri" (EVar "uri")) (fa "isLoc" (EVar "loc")) (fa "isMethods" (EVar "methods")) (fa "isDerived" (EVar "derived")) (fa "isFirst" (EVar "first")) (fa "isLast" (EVar "last")))))))
(DTypeSig false "putExternal" (TyFun (TyCon "ExternalUse") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putExternal" ((PVar "use") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "use") "xuNs")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "use") "xuName")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "use") "xuPath")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "use") "xuLoc")) (EVar "w")))))
(DTypeSig false "getExternal" (TyFun (TyCon "Reader") (TyCon "ExternalUse")))
(DFunDef false "getExternal" ((PVar "r")) (EBlock (DoLet false false (PVar "ns") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "name") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "path") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoExpr (ERecordCreate "ExternalUse" ((fa "xuNs" (EVar "ns")) (fa "xuName" (EVar "name")) (fa "xuPath" (EVar "path")) (fa "xuLoc" (EVar "loc")))))))
(DTypeSig false "putTok" (TyFun (TyCon "Tok") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putTok" ((PVar "t") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "t") "tkText")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "t") "tkLoc")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putNatural") (EApp (EVar "bits") (EListLit (EFieldAccess (EVar "t") "tkQualifier") (EFieldAccess (EVar "t") "tkAfterDot") (EFieldAccess (EVar "t") "tkLabel") (EFieldAccess (EVar "t") "tkAfterEqual") (EFieldAccess (EVar "t") "tkBeforeEqual") (EFieldAccess (EVar "t") "tkBraced") (EFieldAccess (EVar "t") "tkInBrace") (EFieldAccess (EVar "t") "tkPath")))) (EVar "w")))))
(DTypeSig false "getTok" (TyFun (TyCon "Reader") (TyCon "Tok")))
(DFunDef false "getTok" ((PVar "r")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoLet false false (PVar "marks") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false true (PVar "mark") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "marks")) (EVar "i"))) (ELit (LInt 1))) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">=" (EVar "marks") (ELit (LInt 256))) (EApp (EVar "refuse") (EVar "r")) (ELit LUnit))) (DoExpr (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkLoc" (EVar "loc")) (fa "tkQualifier" (EApp (EVar "mark") (ELit (LInt 0)))) (fa "tkAfterDot" (EApp (EVar "mark") (ELit (LInt 1)))) (fa "tkLabel" (EApp (EVar "mark") (ELit (LInt 2)))) (fa "tkAfterEqual" (EApp (EVar "mark") (ELit (LInt 3)))) (fa "tkBeforeEqual" (EApp (EVar "mark") (ELit (LInt 4)))) (fa "tkBraced" (EApp (EVar "mark") (ELit (LInt 5)))) (fa "tkInBrace" (EApp (EVar "mark") (ELit (LInt 6)))) (fa "tkPath" (EApp (EVar "mark") (ELit (LInt 7)))))))))
(DTypeSig false "bits" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "bits" ((PList)) (ELit (LInt 0)))
(DFunDef false "bits" ((PCons (PVar "b") (PVar "rest"))) (EBinOp "+" (EIf (EVar "b") (ELit (LInt 1)) (ELit (LInt 0))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "bits") (EVar "rest")))))
(DTypeSig false "putLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putLoc" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EVar "file")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "line")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "col")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "endLine")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "endCol")) (EVar "w")))))
(DTypeSig false "getLoc" (TyFun (TyCon "Reader") (TyCon "Loc")))
(DFunDef false "getLoc" ((PVar "r")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "line") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "col") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "endLine") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "endCol") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))))
(DTypeSig false "putTextPair" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putTextPair" ((PTuple (PVar "a") (PVar "b")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "b")) (EVar "w")))))
(DTypeSig false "getTextPair" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "getTextPair" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getText") (EVar "r"))) (DoExpr (ETuple (EVar "a") (EVar "b")))))
(DTypeSig false "putIntPair" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putIntPair" ((PTuple (PVar "a") (PVar "b")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putInt") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "b")) (EVar "w")))))
(DTypeSig false "getIntPair" (TyFun (TyCon "Reader") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "getIntPair" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (ETuple (EVar "a") (EVar "b")))))
(DTypeSig false "putKeyed" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Writer") (TyCon "Unit"))) (TyFun (TyTuple (TyCon "String") (TyVar "a")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "putKeyed" ((PVar "put") (PTuple (PVar "key") (PVar "item")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "put") (EVar "item")) (EVar "w")))))
(DTypeSig false "getKeyed" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyVar "a")))))
(DFunDef false "getKeyed" ((PVar "get") (PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "item") (EApp (EVar "get") (EVar "r"))) (DoExpr (ETuple (EVar "key") (EVar "item")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "Bytes"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256Fast"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("tools" "index_wire") ((mem "Reader" false) (mem "Writer" false) (mem "failed" false) (mem "finished" false) (mem "getBool" false) (mem "getInt" false) (mem "getList" false) (mem "getNatural" false) (mem "getOption" false) (mem "getText" false) (mem "newReaderBelow" false) (mem "newWriter" false) (mem "putBool" false) (mem "putInt" false) (mem "putList" false) (mem "putNatural" false) (mem "putOption" false) (mem "putText" false) (mem "refuse" false) (mem "writtenBelow" false))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "FilePack" false) (mem "getPack" false) (mem "putPack" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Answer" true) (mem "NameRow" true) (mem "ScopeRead" true) (mem "ScopeWrite" true))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "DeclForm" true) (mem "Declared" true) (mem "ImplSite" true))))
(DUse false (UseGroup ("tools" "refindex_held") ((mem "Held" true) (mem "Indexed" true))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DData Public "ExternalUse" () ((variant "ExternalUse" (ConNamed (field "xuNs" (TyCon "String")) (field "xuName" (TyCon "String")) (field "xuPath" (TyCon "String")) (field "xuLoc" (TyCon "Loc"))))) ())
(DData Public "Extra" () ((variant "Extra" (ConNamed (field "exSite" (TyCon "String")) (field "exEntry" (TyCon "Bool")) (field "exAsked" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))) (field "exWritten" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (field "exBelow" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "exLeft" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Tok")))) (field "exExampleLines" (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit")))) (field "exPack" (TyCon "FilePack")) (field "exDeclared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "exImpls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "exModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "exAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "exRenames" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "exExternal" (TyApp (TyCon "List") (TyCon "ExternalUse")))))) ())
(DTypeSig false "formatMark" (TyCon "Int"))
(DFunDef false "formatMark" () (ELit (LInt 20261225)))
(DTypeSig false "endMark" (TyCon "Int"))
(DFunDef false "endMark" () (ELit (LInt 7)))
(DTypeSig true "encodeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyFun (TyCon "Extra") (TyApp (TyCon "Option") (TyCon "Bytes.Bytes"))))))))
(DFunDef false "encodeEntry" ((PVar "top") (PVar "scope") (PVar "path") (PVar "held") (PVar "extra")) (EBlock (DoLet false false (PVar "w") (EApp (EVar "newWriter") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "formatMark")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "scope")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "path")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "held") "hdText")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "held") "hdKey")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putIndexed") (EFieldAccess (EVar "held") "hdIndexed")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putExtra") (EVar "extra")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putNatural") (EVar "endMark")) (EVar "w"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "body")) (EApp (EVar "Bytes.concat") (EListLit (EVar "body") (EApp (EVar "Sha256Fast.digest") (EVar "body")))))) (EApp (EApp (EVar "writtenBelow") (EVar "top")) (EVar "w"))))))
(DTypeSig false "sealSize" (TyCon "Int"))
(DFunDef false "sealSize" () (ELit (LInt 32)))
(DTypeSig true "decodeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bytes.Bytes") (TyApp (TyCon "Option") (TyTuple (TyCon "Held") (TyCon "Extra")))))))))
(DFunDef false "decodeEntry" ((PVar "top") (PVar "scope") (PVar "path") (PVar "text") (PVar "bytes")) (EBlock (DoLet false false (PTuple (PVar "body") (PVar "seal")) (EApp (EApp (EVar "Bytes.splitAt") (EBinOp "-" (EApp (EVar "Bytes.length") (EVar "bytes")) (EVar "sealSize"))) (EVar "bytes"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "newReaderBelow") (EVar "top")) (EVar "body"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EApp (EVar "Bytes.length") (EVar "bytes")) (EVar "sealSize")) (EBinOp "/=" (EApp (EVar "Sha256Fast.digest") (EVar "body")) (EVar "seal"))) (EBinOp "/=" (EApp (EVar "getNatural") (EVar "r")) (EVar "formatMark"))) (EBinOp "/=" (EApp (EVar "getText") (EVar "r")) (EVar "scope"))) (EBinOp "/=" (EApp (EVar "getText") (EVar "r")) (EVar "path"))) (EBinOp "/=" (EApp (EVar "getText") (EVar "r")) (EVar "text"))) (EVar "None") (EBlock (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "indexed") (EApp (EVar "getIndexed") (EVar "r"))) (DoLet false false (PVar "extra") (EApp (EVar "getExtra") (EVar "r"))) (DoLet false false (PVar "last") (EApp (EVar "getNatural") (EVar "r"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "last") (EVar "endMark")) (EApp (EVar "finished") (EVar "r"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (ERecordCreate "Held" ((fa "hdText" (EVar "text")) (fa "hdKey" (EVar "key")) (fa "hdIndexed" (EVar "indexed")))) (EVar "e")))) (EVar "extra")) (EVar "None"))))))))
(DTypeSig false "putIndexed" (TyFun (TyCon "Indexed") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putIndexed" ((PVar "indexed") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EFieldAccess (EVar "indexed") "ixImports")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putScopeWrite")) (EFieldAccess (EVar "indexed") "ixScope")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (ELam ((PTuple (PVar "read") (PVar "answer")) (PVar "w'")) (EBlock (DoExpr (EApp (EApp (EVar "putScopeRead") (EVar "read")) (EVar "w'"))) (DoExpr (EApp (EApp (EVar "putAnswer") (EVar "answer")) (EVar "w'")))))) (EFieldAccess (EVar "indexed") "ixReads")) (EVar "w")))))
(DTypeSig false "getIndexed" (TyFun (TyCon "Reader") (TyCon "Indexed")))
(DFunDef false "getIndexed" ((PVar "r")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "getList") (EVar "getScopeWrite")) (EVar "r"))) (DoLet false false (PVar "reads") (EApp (EApp (EVar "getList") (ELam ((PVar "r'")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "getScopeRead") (EVar "r'"))) (DoLet false false (PVar "answer") (EApp (EVar "getAnswer") (EVar "r'"))) (DoExpr (ETuple (EVar "read") (EVar "answer")))))) (EVar "r"))) (DoExpr (ERecordCreate "Indexed" ((fa "ixImports" (EVar "imports")) (fa "ixScope" (EVar "scope")) (fa "ixReads" (EVar "reads")))))))
(DTypeSig false "putScopeWrite" (TyFun (TyCon "ScopeWrite") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putScopeWrite" ((PCon "TypeCtors" (PVar "ty") (PVar "ctors")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 0))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "ty")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EVar "ctors")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "InterfaceMethods" (PVar "iface") (PVar "methods")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 1))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "iface")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putTextPair")) (EVar "methods")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "RecordCtor" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 2))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "EffectLabel" (PVar "a") (PVar "b") (PVar "c")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 3))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "b")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "c")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "TypeOrigin" (PVar "slot") (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 4))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "Origin" (PVar "hidden") (PVar "slot") (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 5))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EVar "hidden")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeWrite" ((PCon "Member" (PVar "hidden") (PVar "a") (PVar "b") (PVar "c") (PVar "d")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 6))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EVar "hidden")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "b")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "c")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "d")) (EVar "w")))))
(DTypeSig false "getScopeWrite" (TyFun (TyCon "Reader") (TyCon "ScopeWrite")))
(DFunDef false "getScopeWrite" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "ty") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TypeCtors") (EVar "ty")) (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r")))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "iface") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EVar "InterfaceMethods") (EVar "iface")) (EApp (EApp (EVar "getList") (EVar "getTextPair")) (EVar "r")))))) (arm (PLit (LInt 2)) () (EApp (EVar "RecordCtor") (EApp (EVar "getText") (EVar "r")))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "EffectLabel") (EVar "a")) (EVar "b")) (EVar "c"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TypeOrigin") (EVar "slot")) (EVar "key"))))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "hidden") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "slot") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "Origin") (EVar "hidden")) (EVar "slot")) (EVar "key"))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "hidden") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "a") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "d") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Member") (EVar "hidden")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d"))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EApp (EVar "RecordCtor") (ELit (LString ""))))))))
(DTypeSig false "putScopeRead" (TyFun (TyCon "ScopeRead") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putScopeRead" ((PCon "ReadOrigin" (PVar "hidden") (PVar "slot")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (EIf (EVar "hidden") (ELit (LInt 1)) (ELit (LInt 0)))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadMembers" (PVar "hidden") (PVar "mid")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (EIf (EVar "hidden") (ELit (LInt 3)) (ELit (LInt 2)))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "mid")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadLabels" (PVar "mid")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 4))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "mid")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadTypes" (PVar "slot")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 5))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "slot")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadCtors" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 6))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadMethods" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 7))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DFunDef false "putScopeRead" ((PCon "ReadRecord" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 8))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w")))))
(DTypeSig false "getScopeRead" (TyFun (TyCon "Reader") (TyCon "ScopeRead")))
(DFunDef false "getScopeRead" ((PVar "r")) (EBlock (DoLet false false (PVar "tag") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false false (PVar "text") (EApp (EVar "getText") (EVar "r"))) (DoExpr (EMatch (EVar "tag") (arm (PLit (LInt 0)) () (EApp (EApp (EVar "ReadOrigin") (EVar "False")) (EVar "text"))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "ReadOrigin") (EVar "True")) (EVar "text"))) (arm (PLit (LInt 2)) () (EApp (EApp (EVar "ReadMembers") (EVar "False")) (EVar "text"))) (arm (PLit (LInt 3)) () (EApp (EApp (EVar "ReadMembers") (EVar "True")) (EVar "text"))) (arm (PLit (LInt 4)) () (EApp (EVar "ReadLabels") (EVar "text"))) (arm (PLit (LInt 5)) () (EApp (EVar "ReadTypes") (EVar "text"))) (arm (PLit (LInt 6)) () (EApp (EVar "ReadCtors") (EVar "text"))) (arm (PLit (LInt 7)) () (EApp (EVar "ReadMethods") (EVar "text"))) (arm (PLit (LInt 8)) () (EApp (EVar "ReadRecord") (EVar "text"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EApp (EVar "ReadRecord") (ELit (LString ""))))))))))
(DTypeSig false "putAnswer" (TyFun (TyCon "Answer") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putAnswer" ((PCon "GotKey" (PVar "key")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 0))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EVar "putText")) (EVar "key")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotRows" (PVar "rows")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 1))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (ELam ((PVar "row") (PVar "w'")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "row") "ns")) (EVar "w'"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "row") "name")) (EVar "w'"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "row") "key")) (EVar "w'")))))) (EVar "rows")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotPairs" (PVar "pairs")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 2))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putTextPair")) (EVar "pairs")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotNames" (PVar "names")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 3))) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EVar "names")) (EVar "w")))))
(DFunDef false "putAnswer" ((PCon "GotFlag" (PVar "flag")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putNatural") (ELit (LInt 4))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EVar "flag")) (EVar "w")))))
(DTypeSig false "getAnswer" (TyFun (TyCon "Reader") (TyCon "Answer")))
(DFunDef false "getAnswer" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "GotKey") (EApp (EApp (EVar "getOption") (EVar "getText")) (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "GotRows") (EApp (EApp (EVar "getList") (ELam ((PVar "r'")) (EBlock (DoLet false false (PVar "ns") (EApp (EVar "getText") (EVar "r'"))) (DoLet false false (PVar "name") (EApp (EVar "getText") (EVar "r'"))) (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r'"))) (DoExpr (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "ns") (EVar "name") (EVar "key"))) (TyApp (TyCon "NameRow") (TyVar "_a"))))))) (EVar "r")))) (arm (PLit (LInt 2)) () (EApp (EVar "GotPairs") (EApp (EApp (EVar "getList") (EVar "getTextPair")) (EVar "r")))) (arm (PLit (LInt 3)) () (EApp (EVar "GotNames") (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r")))) (arm (PLit (LInt 4)) () (EApp (EVar "GotFlag") (EApp (EVar "getBool") (EVar "r")))) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EApp (EVar "GotFlag") (EVar "False")))))))
(DTypeSig false "putExtra" (TyFun (TyCon "Extra") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putExtra" ((PVar "extra") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "extra") "exSite")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "extra") "exEntry")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EApp (EVar "putOption") (EVar "putText")))) (EFieldAccess (EVar "extra") "exAsked")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EApp (EVar "putList") (EApp (EVar "putList") (EVar "putText")))) (EFieldAccess (EVar "extra") "exWritten")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EApp (EVar "putList") (EVar "putIntPair"))) (EFieldAccess (EVar "extra") "exBelow")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EApp (EVar "putList") (EVar "putTok"))) (EFieldAccess (EVar "extra") "exLeft")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (ELam ((PVar "lines") (PVar "w'")) (EApp (EApp (EApp (EVar "putList") (EVar "putInt")) (EApp (EVar "hmKeys") (EVar "lines"))) (EVar "w'")))) (EFieldAccess (EVar "extra") "exExampleLines")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putPack") (EFieldAccess (EVar "extra") "exPack")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putDeclared")) (EFieldAccess (EVar "extra") "exDeclared")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putImpl")) (EFieldAccess (EVar "extra") "exImpls")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EApp (EVar "putList") (EVar "putText")))) (EFieldAccess (EVar "extra") "exModules")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putTextPair")) (EFieldAccess (EVar "extra") "exAliases")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EApp (EVar "putList") (EVar "putText")))) (EFieldAccess (EVar "extra") "exRenames")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putExternal")) (EFieldAccess (EVar "extra") "exExternal")) (EVar "w")))))
(DTypeSig false "getExtra" (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyCon "Extra"))))
(DFunDef false "getExtra" ((PVar "r")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "entry") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "asked") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EApp (EVar "getOption") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "spellings") (EApp (EApp (EVar "getOption") (EApp (EVar "getList") (EApp (EVar "getList") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "below") (EApp (EApp (EVar "getOption") (EApp (EVar "getList") (EVar "getIntPair"))) (EVar "r"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "getOption") (EApp (EVar "getList") (EVar "getTok"))) (EVar "r"))) (DoLet false false (PVar "exampleLines") (EApp (EApp (EVar "getOption") (ELam ((PVar "r'")) (EApp (EVar "lineSet") (EApp (EApp (EVar "getList") (EVar "getInt")) (EVar "r'"))))) (EVar "r"))) (DoLet false false (PVar "pack") (EApp (EVar "getPack") (EVar "r"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "getList") (EVar "getDeclared")) (EVar "r"))) (DoLet false false (PVar "impls") (EApp (EApp (EVar "getList") (EVar "getImpl")) (EVar "r"))) (DoLet false false (PVar "modules") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EApp (EVar "getList") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "aliases") (EApp (EApp (EVar "getList") (EVar "getTextPair")) (EVar "r"))) (DoLet false false (PVar "renames") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EApp (EVar "getList") (EVar "getText")))) (EVar "r"))) (DoLet false false (PVar "external") (EApp (EApp (EVar "getList") (EVar "getExternal")) (EVar "r"))) (DoExpr (EIf (EApp (EVar "failed") (EVar "r")) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ERecordCreate "Extra" ((fa "exSite" (EVar "site")) (fa "exEntry" (EVar "entry")) (fa "exAsked" (EVar "asked")) (fa "exWritten" (EVar "spellings")) (fa "exBelow" (EVar "below")) (fa "exLeft" (EVar "left")) (fa "exExampleLines" (EVar "exampleLines")) (fa "exPack" (EVar "p")) (fa "exDeclared" (EVar "declared")) (fa "exImpls" (EVar "impls")) (fa "exModules" (EVar "modules")) (fa "exAliases" (EVar "aliases")) (fa "exRenames" (EVar "renames")) (fa "exExternal" (EVar "external")))))) (EVar "pack"))))))
(DTypeSig false "lineSet" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "lineSet" ((PVar "lines")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "line")) (EApp (EApp (EApp (EVar "hmSet") (EVar "line")) (ELit LUnit)) (EVar "held")))) (EVar "lines"))) (DoExpr (EVar "held"))))
(DTypeSig false "putDeclared" (TyFun (TyCon "Declared") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putDeclared" ((PVar "d") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcKey")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcNs")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcName")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcModule")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putOption") (EVar "putText")) (EFieldAccess (EVar "d") "dcOwner")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "d") "dcUri")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "d") "dcLoc")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "d") "dcExact")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "d") "dcPublic")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putNatural") (EApp (EVar "formNumber") (EFieldAccess (EVar "d") "dcForm"))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "d") "dcFirst")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "d") "dcLast")) (EVar "w")))))
(DTypeSig false "getDeclared" (TyFun (TyCon "Reader") (TyCon "Declared")))
(DFunDef false "getDeclared" ((PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "ns") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "name") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "mid") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "owner") (EApp (EApp (EVar "getOption") (EVar "getText")) (EVar "r"))) (DoLet false false (PVar "uri") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoLet false false (PVar "exact") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "isPublic") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "form") (EApp (EVar "getForm") (EVar "r"))) (DoLet false false (PVar "first") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "last") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (ERecordCreate "Declared" ((fa "dcKey" (EVar "key")) (fa "dcNs" (EVar "ns")) (fa "dcName" (EVar "name")) (fa "dcModule" (EVar "mid")) (fa "dcOwner" (EVar "owner")) (fa "dcUri" (EVar "uri")) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "exact")) (fa "dcPublic" (EVar "isPublic")) (fa "dcForm" (EVar "form")) (fa "dcFirst" (EVar "first")) (fa "dcLast" (EVar "last")))))))
(DTypeSig false "formNumber" (TyFun (TyCon "DeclForm") (TyCon "Int")))
(DFunDef false "formNumber" ((PCon "FormSignature")) (ELit (LInt 0)))
(DFunDef false "formNumber" ((PCon "FormInterface")) (ELit (LInt 1)))
(DFunDef false "formNumber" ((PCon "FormPlain")) (ELit (LInt 2)))
(DTypeSig false "getForm" (TyFun (TyCon "Reader") (TyCon "DeclForm")))
(DFunDef false "getForm" ((PVar "r")) (EMatch (EApp (EVar "getNatural") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "FormSignature")) (arm (PLit (LInt 1)) () (EVar "FormInterface")) (arm (PLit (LInt 2)) () (EVar "FormPlain")) (arm PWild () (EBlock (DoExpr (EApp (EVar "refuse") (EVar "r"))) (DoExpr (EVar "FormPlain"))))))
(DTypeSig false "putImpl" (TyFun (TyCon "ImplSite") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putImpl" ((PVar "site") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "site") "isIface")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EVar "putText")) (EFieldAccess (EVar "site") "isTypes")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "site") "isUri")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "site") "isLoc")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EVar "putList") (EApp (EVar "putKeyed") (EVar "putLoc"))) (EFieldAccess (EVar "site") "isMethods")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putBool") (EFieldAccess (EVar "site") "isDerived")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "site") "isFirst")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EFieldAccess (EVar "site") "isLast")) (EVar "w")))))
(DTypeSig false "getImpl" (TyFun (TyCon "Reader") (TyCon "ImplSite")))
(DFunDef false "getImpl" ((PVar "r")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "getList") (EVar "getText")) (EVar "r"))) (DoLet false false (PVar "uri") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoLet false false (PVar "methods") (EApp (EApp (EVar "getList") (EApp (EVar "getKeyed") (EVar "getLoc"))) (EVar "r"))) (DoLet false false (PVar "derived") (EApp (EVar "getBool") (EVar "r"))) (DoLet false false (PVar "first") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "last") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (ERecordCreate "ImplSite" ((fa "isIface" (EVar "iface")) (fa "isTypes" (EVar "types")) (fa "isUri" (EVar "uri")) (fa "isLoc" (EVar "loc")) (fa "isMethods" (EVar "methods")) (fa "isDerived" (EVar "derived")) (fa "isFirst" (EVar "first")) (fa "isLast" (EVar "last")))))))
(DTypeSig false "putExternal" (TyFun (TyCon "ExternalUse") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putExternal" ((PVar "use") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "use") "xuNs")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "use") "xuName")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "use") "xuPath")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "use") "xuLoc")) (EVar "w")))))
(DTypeSig false "getExternal" (TyFun (TyCon "Reader") (TyCon "ExternalUse")))
(DFunDef false "getExternal" ((PVar "r")) (EBlock (DoLet false false (PVar "ns") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "name") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "path") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoExpr (ERecordCreate "ExternalUse" ((fa "xuNs" (EVar "ns")) (fa "xuName" (EVar "name")) (fa "xuPath" (EVar "path")) (fa "xuLoc" (EVar "loc")))))))
(DTypeSig false "putTok" (TyFun (TyCon "Tok") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putTok" ((PVar "t") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EFieldAccess (EVar "t") "tkText")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putLoc") (EFieldAccess (EVar "t") "tkLoc")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putNatural") (EApp (EVar "bits") (EListLit (EFieldAccess (EVar "t") "tkQualifier") (EFieldAccess (EVar "t") "tkAfterDot") (EFieldAccess (EVar "t") "tkLabel") (EFieldAccess (EVar "t") "tkAfterEqual") (EFieldAccess (EVar "t") "tkBeforeEqual") (EFieldAccess (EVar "t") "tkBraced") (EFieldAccess (EVar "t") "tkInBrace") (EFieldAccess (EVar "t") "tkPath")))) (EVar "w")))))
(DTypeSig false "getTok" (TyFun (TyCon "Reader") (TyCon "Tok")))
(DFunDef false "getTok" ((PVar "r")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "getLoc") (EVar "r"))) (DoLet false false (PVar "marks") (EApp (EVar "getNatural") (EVar "r"))) (DoLet false true (PVar "mark") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "marks")) (EVar "i"))) (ELit (LInt 1))) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">=" (EVar "marks") (ELit (LInt 256))) (EApp (EVar "refuse") (EVar "r")) (ELit LUnit))) (DoExpr (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkLoc" (EVar "loc")) (fa "tkQualifier" (EApp (EVar "mark") (ELit (LInt 0)))) (fa "tkAfterDot" (EApp (EVar "mark") (ELit (LInt 1)))) (fa "tkLabel" (EApp (EVar "mark") (ELit (LInt 2)))) (fa "tkAfterEqual" (EApp (EVar "mark") (ELit (LInt 3)))) (fa "tkBeforeEqual" (EApp (EVar "mark") (ELit (LInt 4)))) (fa "tkBraced" (EApp (EVar "mark") (ELit (LInt 5)))) (fa "tkInBrace" (EApp (EVar "mark") (ELit (LInt 6)))) (fa "tkPath" (EApp (EVar "mark") (ELit (LInt 7)))))))))
(DTypeSig false "bits" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "bits" ((PList)) (ELit (LInt 0)))
(DFunDef false "bits" ((PCons (PVar "b") (PVar "rest"))) (EBinOp "+" (EIf (EVar "b") (ELit (LInt 1)) (ELit (LInt 0))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "bits") (EVar "rest")))))
(DTypeSig false "putLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putLoc" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EVar "file")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "line")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "col")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "endLine")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "endCol")) (EVar "w")))))
(DTypeSig false "getLoc" (TyFun (TyCon "Reader") (TyCon "Loc")))
(DFunDef false "getLoc" ((PVar "r")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "line") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "col") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "endLine") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "endCol") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))))
(DTypeSig false "putTextPair" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putTextPair" ((PTuple (PVar "a") (PVar "b")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putText") (EVar "b")) (EVar "w")))))
(DTypeSig false "getTextPair" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "getTextPair" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getText") (EVar "r"))) (DoExpr (ETuple (EVar "a") (EVar "b")))))
(DTypeSig false "putIntPair" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Writer") (TyCon "Unit"))))
(DFunDef false "putIntPair" ((PTuple (PVar "a") (PVar "b")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putInt") (EVar "a")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "putInt") (EVar "b")) (EVar "w")))))
(DTypeSig false "getIntPair" (TyFun (TyCon "Reader") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "getIntPair" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "getInt") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "getInt") (EVar "r"))) (DoExpr (ETuple (EVar "a") (EVar "b")))))
(DTypeSig false "putKeyed" (TyFun (TyFun (TyVar "a") (TyFun (TyCon "Writer") (TyCon "Unit"))) (TyFun (TyTuple (TyCon "String") (TyVar "a")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "putKeyed" ((PVar "put") (PTuple (PVar "key") (PVar "item")) (PVar "w")) (EBlock (DoExpr (EApp (EApp (EVar "putText") (EVar "key")) (EVar "w"))) (DoExpr (EApp (EApp (EVar "put") (EVar "item")) (EVar "w")))))
(DTypeSig false "getKeyed" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyVar "a")))))
(DFunDef false "getKeyed" ((PVar "get") (PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "getText") (EVar "r"))) (DoLet false false (PVar "item") (EApp (EVar "get") (EVar "r"))) (DoExpr (ETuple (EVar "key") (EVar "item")))))
