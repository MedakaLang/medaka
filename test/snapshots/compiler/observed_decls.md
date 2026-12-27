# META
source_lines=657
stages=DESUGAR,MARK
# SOURCE
-- What another module reads of a module's declarations, as text: the part of a
-- module that a change must reach for its importers to be checked or lowered
-- again.

import frontend.ast.{
  ConPayload(..), Decl(..), Field(..), FunClause(..), IfaceMethod(..),
  ImplMethod(..), LetBind(..), MethodDefault(..), Pat(..), Ty(..),
  UseMember(..), UsePath(..), Variant(..), bareDecl, declAttrs, noBinderId,
  noDeclLoc
}
import frontend.ast_codec.{declsSExp}
import frontend.decl_heads.{declHeads}
import frontend.marker.{declRefs}
import frontend.visibility.{
  declExportsCtors, declExportsIn, directIn, nsTypes, nsValues
}
import frontend.import_qualifier.{derivedQualifier, usedQualifiers}
import list.{reverse}
import string.{join}
import support.char.{isLower, isUpper}
import support.ordmap.{
  OrdMap, omFromNames, omEmpty, omHasKey, omInsert, omKeys, omLookup
}
import support.sexp_value.{SExp(..), renderSExp}

-- The declarations of module [mid] that another module of a program of the
-- modules [among] is checked and lowered against, as text that holds no
-- location and no binder id: two sources with equal text give every importer
-- the same check.  An importer reads a type, interface, effect and extern
-- declaration whole, and the types of the module's names, which the checker
-- decides from its signatures and from the body of a function that has no
-- signature.  Of a definition that takes no parameter it also reads whether it
-- is a value, when a use of the name takes a dictionary: the signature writes
-- a context, at its head or under its effect row, or the definition is an impl
-- method or in a `let rec` group (`types/tc_groups.identIsValue`, which answers
-- for a name whose signature writes no context without its body).  So the
-- bodies left out are those of a definition with a signature that either has
-- parameters or writes no context (`readsNoBody`), of an impl method with
-- parameters, of a `test` and of a `prop`.  Of the names
-- the module does not export it reads those a body it reads mentions
-- (`readByImporters`), unless it is the module's test sibling, which reads
-- them all (`readWhole`).  Of the names an import lists one by one it reads
-- those a declaration it reads writes (`importsRead`), and the sibling again
-- reads them all.
export
observedDecls : OrdMap Unit -> String -> List Decl -> String
observedDecls among mid decls = observedText mid (observedRead among mid decls)

-- The declarations `observedDecls` writes.
export
observedRead : OrdMap Unit -> String -> List Decl -> List Decl
observedRead among mid decls = readDecls omEmpty among mid decls

-- `observedDecls`' text of [read], what `observedRead` gave of module [mid] or
-- that with its ids replaced.
export
observedText : String -> List Decl -> String
observedText mid read = renderSExp (unplaced mid (declsSExp read))

-- The declarations `observedDecls` writes, when [brought] says what the
-- `T(..)` members of its imports bring (`broughtNames`).
readDecls : OrdMap (List String) ->
  OrdMap Unit ->
  String ->
  List Decl ->
  List Decl
readDecls brought among mid decls =
  importsReadIn (readWhole among mid) brought (keptDecls among mid decls)

-- `importsRead`, or [decls] as they are when the module's test sibling reads
-- them ([whole]): the sibling sees every name the module imports, written by a
-- declaration another module reads or not.
importsReadIn : Bool -> OrdMap (List String) -> List Decl -> List Decl
importsReadIn whole brought decls =
  if whole then decls else importsRead brought decls

-- The declarations `readDecls` gives, each import as the module writes it.
keptDecls : OrdMap Unit -> String -> List Decl -> List Decl
keptDecls among mid decls =
  let signed = omFromNames (flatMap signedName decls) omEmpty
  let plain = omFromNames (flatMap plainlySigned decls) omEmpty
  let observed =
    filterMap
      (observedDecl signed plain)
      (zipDecls decls (declHeads (_ => True) decls))
  if readWhole among mid then observed else readByImporters observed

-- [decls] with each import that is not re-exported listing, of the names it
-- gives one by one, those another of [decls] writes, and without an import of
-- names that is left with none.  A module's import says to another module how
-- the names in the declarations read of it resolve; a function or a type it
-- imports for the bodies nobody else reads says nothing.  Which modules it
-- sees is no part of that: a reader is keyed on the modules it sees by their
-- names (`driver.interface_files.observedFileKeys`,
-- `tools.emit_units.weakKey`).  A member written `T(..)` brings the type and
-- names the imported module decides (`frontend.visibility.expandMemberNames`).
-- Where [brought] gives the names it brings at most, it is read as written
-- when another of [decls] writes one of them, and as `T` alone when one
-- writes `T` and none of them; where [brought] gives none it stays listed,
-- written or not.  An import whose qualifier a declaration writes stays, with
-- the members left.
importsRead : OrdMap (List String) -> List Decl -> List Decl
importsRead brought decls =
  let asked = flatMap (listedNames brought) decls
  if isEmpty asked then
    decls
  else
    let others = filter (decl => not (isImport decl)) decls
    let written =
      atomsAmong (omFromNames asked omEmpty) (declsSExp others) omEmpty
    let qualifiers = omFromNames (usedQualifiers decls) omEmpty
    filterMap
      (decl => match decl
        DUse False (UseGroup path members) loc =>
          let read = filterMap (memberRead brought written path) members
          if isEmpty read
            && not (isEmpty members)
            && not (qualifierWritten qualifiers (UseGroup path members)) then
            None
          else
            Some (DUse False (UseGroup path read) loc)
        _ => Some decl)
      decls

export
isImport : Decl -> Bool
isImport decl = match bareDecl decl
  DUse _ _ _ => True
  _ => False

-- Whether [path] derives a qualifier among [qualifiers].
qualifierWritten : OrdMap Unit -> UsePath -> Bool
qualifierWritten qualifiers path = match derivedQualifier path
  Some q => omHasKey q qualifiers
  None => False

-- The names a private import of names gives, each as the module writes it: a
-- function or a value, a type, an interface or an effect label listed without
-- `(..)`, and a type listed with it together with what [brought] says it
-- brings.
listedNames : OrdMap (List String) -> Decl -> List String
listedNames brought (DUse False (UseGroup path members) _) =
  flatMap (member => optionOr [] (namesListed brought path member)) members
listedNames _ _ = []

-- The names by which the member of an import of the module at [path] is read:
-- one of them written is the member read.  None for a member that is read
-- whatever is written.
namesListed : OrdMap (List String) ->
  List String ->
  UseMember ->
  Option (List String)
namesListed brought path (UseMember name True _ alias) =
  map
    (optionOr name alias :: _)
    (omLookup (broughtKey (join "." path) name) brought)
namesListed _ _ member = map (name => [name]) (nameListed member)

-- What is read of the member of an import of the module at [path], when the
-- declarations read beside it write the names [written]; none when nothing.
memberRead : OrdMap (List String) ->
  OrdMap Unit ->
  List String ->
  UseMember ->
  Option UseMember
memberRead brought written path (member@(UseMember name True loc alias)) =
  match omLookup (broughtKey (join "." path) name) brought
    Some names =>
      if any (given => omHasKey given written) names then
        Some member
      else if omHasKey (optionOr name alias) written then
        Some (UseMember name False loc alias)
      else
        None
    None => Some member
memberRead _ written _ member = match nameListed member
  Some name => if omHasKey name written then Some member else None
  None => Some member

-- What a member `T(..)` of an import of a module brings at most, for each
-- `data` type and `newtype` `T` the modules [program] declare: the names of
-- its constructors and their fields, under `broughtKey` of the module and
-- `T`.  A type a module hands on from another has no row, and neither has an
-- interface.
export
broughtNames : List (String, List Decl) -> OrdMap (List String)
broughtNames program =
  fold
    (acc (mid, decls) =>
      fold
        (inner decl => match typeName decl
          Some name =>
            omInsert
              (broughtKey mid name)
              (optionOr [] (typeUseNames decl))
              inner
          None => inner)
        acc
        decls)
    omEmpty
    program

broughtKey : String -> String -> String
broughtKey mid name = "\{mid} \{name}"

-- The name of the type a `data` or `newtype` declaration declares.
export
typeName : Decl -> Option String
typeName decl = match bareDecl decl
  DData { dataName, ... } => Some dataName
  DNewtype { newtypeName, ... } => Some newtypeName
  _ => None

-- The names a use of the constructors or the fields of a type declaration
-- writes: those of its constructors and of their fields.  None for a
-- declaration that has no constructor.
typeUseNames : Decl -> Option (List String)
typeUseNames decl = match bareDecl decl
  DData { dataCtors, dataExtern, ... } if not dataExtern
    && not (isEmpty dataCtors) =>
    Some
      (flatMap
        ((Variant ctor payload) =>
          ctor
            :: (match payload
              ConNamed fields _ => map ((Field label _) => label) fields
              ConPos _ => []))
        dataCtors)
  DNewtype { newtypeCtor, ... } => Some [newtypeCtor]
  _ => None

-- `typeUseNames` of a declaration whose constructors can be told apart from
-- its head: one with no parameter.  The kind of a parameter that declares none
-- is worked out from the constructors (`types.tc_env.kindsFixpoint`), and a
-- module reads it wherever it writes the type's name, in its own types too.
export
typeAloneNames : Decl -> Option (List String)
typeAloneNames decl = match bareDecl decl
  DData { dataParams = [], ... } => typeUseNames decl
  DNewtype { newtypeParams = [], ... } => typeUseNames decl
  _ => None

-- Whether [decl] exports its constructors and fields to the modules that
-- import it.  A `newtype` never does.
ctorsShown : Decl -> Bool
ctorsShown decl = declExportsCtors (bareDecl decl)

-- Whether another module can write the name of the type [decl] declares.
typeExported : Decl -> Bool
typeExported decl = declExportsIn nsTypes (bareDecl decl)

-- Whether the type declaration [decl] derives no impl.  The impls a `deriving`
-- clause becomes are read by every module that sees the type, whatever name
-- it writes.
derivesNone : Decl -> Bool
derivesNone decl = match bareDecl decl
  DData { dataDerives, ... } => isEmpty dataDerives
  DNewtype { newtypeDerives, ... } => isEmpty newtypeDerives
  _ => False

-- A type declaration without its constructors: what a module that names none
-- of them reads of it.
typeHead : Decl -> Decl
typeHead decl = underAttrs bareHead decl

bareHead : Decl -> Decl
bareHead (d@(DData { ... })) =
  DData { d | dataCtors = [], dataCtorBinders = [], dataCtorLocs = [] }
bareHead (d@(DNewtype { ... })) = DNewtype { d |
  newtypeCtor = "",
  newtypeCtorBinders = [],
  newtypeFieldTy = TyTuple [],
}
bareHead d = d

-- [decl] with [change] made to the declaration under its attributes.
underAttrs : (Decl -> Decl) -> Decl -> Decl
underAttrs change decl = match declAttrs decl
  [] => change decl
  attrs => DAttrib attrs (change (bareDecl decl))

-- An impl with each method that takes parameters once, its patterns
-- wildcards: an importer reads of such a method its name and how many
-- parameters it takes, and nothing of the constructors its clauses match.
implPlain : Decl -> Decl
implPlain decl = underAttrs barePlain decl

barePlain : Decl -> Decl
barePlain (d@(DImpl { methods, ... })) =
  let (plain, _) =
    fold
      ((kept, seen) (method@(ImplMethod name pats body)) =>
        if isEmpty pats then
          (method :: kept, seen)
        else
          let shape = "\{name} \{debug (length pats)}"
          if omHasKey shape seen then
            (kept, seen)
          else
            (
              ImplMethod name (map (_ => PWild) pats) body :: kept,
              omInsert shape () seen,
            ))
      ([], omEmpty)
      methods
  DImpl { d | methods = reverse plain }
barePlain d = d

-- The declarations that hold what an importer reads of the bodies of [decl],
-- which is one `readDecls` gives: a definition and a `let rec` group whole,
-- an impl's methods that take no parameter, and an interface's defaults.
bodied : Decl -> List Decl
bodied decl = match bareDecl decl
  DFunDef _ _ _ _ _ _ => [decl]
  DLetGroup _ _ => [decl]
  DImpl { methods, ... } =>
    clausesAlone
      (filterMap
        ((ImplMethod _ pats body) =>
          if isEmpty pats then Some (FunClause [] body) else None)
        methods)
  DInterface { methods, ... } =>
    clausesAlone
      (flatMap
        (method => match method
          IfaceMethod _ _ (Some (MethodDefault clauses)) _ => clauses
          _ => [])
        methods)
  _ => []

clausesAlone : List FunClause -> List Decl
clausesAlone [] = []
clausesAlone clauses =
  [DLetGroup False [LetBind "" clauses noDeclLoc noBinderId]]

nameListed : UseMember -> Option String
nameListed (UseMember name False _ alias) =
  let local = optionOr name alias
  if isLowerInitial name && isLowerInitial local
    || isUpperInitial name && isUpperInitial local then
    Some local
  else
    None
nameListed _ = None

isLowerInitial : String -> Bool
isLowerInitial name =
  let chars = stringToChars name
  arrayLength chars > 0 && isLower (arrayGetUnsafe 0 chars)

isUpperInitial : String -> Bool
isUpperInitial name =
  let chars = stringToChars name
  arrayLength chars > 0 && isUpper (arrayGetUnsafe 0 chars)

-- [found] with each atom of [tree] that starts as a name does.
wordsOf : SExp -> OrdMap Unit -> OrdMap Unit
wordsOf (SAtom text) found =
  if isLowerInitial text || isUpperInitial text then
    omInsert text () found
  else
    found
wordsOf (SList items) found = fold (acc item => wordsOf item acc) found items

-- [found] with each atom of [tree] that [asked] holds.
atomsAmong : OrdMap Unit -> SExp -> OrdMap Unit -> OrdMap Unit
atomsAmong asked (SAtom text) found =
  if omHasKey text asked then omInsert text () found else found
atomsAmong asked (SList items) found =
  fold (acc item => atomsAmong asked item acc) found items

-- The constructors of one type declaration, told apart from its head.
public export data TypedPart = TypedPart {
  -- the type's name
  tpType : String,
  -- the names a use of them writes (`typeUseNames`)
  tpNames : List String,
  -- whether the source of another module can write one: the type is exported
  -- with its constructors.  Of any other type another module holds them only
  -- in a body it copied.
  tpShown : Bool,
  -- whether the source of another module can write the type's name
  tpExported : Bool,
  -- whether the head stands alone with them: `opRest` holds nothing of the
  -- type, and this text is all another module reads of it
  tpHeadless : Bool,
  -- the declaration, after the imports it reads
  tpText : String,
} deriving (Eq, Debug)

-- What `observedDecls` holds, with some signatures and the constructors of
-- some types taken out of it one by one.  Each text starts with the imports
-- its declarations read (`importsRead`).
public export data ObservedParts = ObservedParts {
  -- each signature that stands alone, by its function's name
  opSigned : List (String, String),
  -- each type declaration whose constructors stand alone
  opTyped : List TypedPart,
  -- the text of everything else
  opRest : String,
  -- the names the bodies in `opRest` mention
  opMentions : List String,
  -- every word those bodies write: a constructor or a field among them is one
  -- the type of a body comes from
  opWords : List String,
}

-- `observedDecls` in parts.  A signature stands alone when the module exports
-- its name, `observedDecl` left no definition of it (`readsNoBody`), and no
-- body the text keeps mentions it.  An importer is checked against such
-- a signature only where it writes the name, so a module that gains one, or
-- changes one, changes what the importers that write the name are checked
-- against and no other's.  A body the text keeps is one an importer's check
-- reads, and what it reads of that body depends on the signatures of the names
-- in it, the module's own or another's: those names are `opMentions`, and the
-- module's own signatures among them stay in the rest.  A module whose test
-- sibling the program holds has no signature that stands alone.
--
-- The constructors of a `data` type or a `newtype` stand alone when no body
-- the text keeps writes one of them or one of their fields (`bodied`).  A
-- module is checked and lowered against a constructor or a field only where
-- it writes its name, or where a body it took from another unit does: a
-- module that writes none reads of the type its head (`typeHead`), which
-- stays in the rest with the kind of declaration, the parameters and the
-- visibility, beside the impls a `deriving` clause became.  The type of a
-- body the text keeps comes from the constructors in it, so a type with a
-- constructor in one stays whole.
--
-- The head of such a type stands alone with its constructors when the type
-- derives nothing (`derivesNone`).  A type whose constructors stand alone has
-- no parameter, so its head says the kind of declaration, the visibility and
-- the name, and a module reads those where it writes the name or holds a
-- constructor.  A module that gains such a type, or loses one, then changes
-- what the modules that write its names read and no other's.
--
-- An import says how the names in a declaration resolve, so each part holds
-- the imports its own declarations read, by what [brought] says a `T(..)`
-- member brings: a name a module imports for the type of one constructor's
-- field is read by the units that name the constructors, and by no other.
export
observedParts : OrdMap (List String) ->
  OrdMap Unit ->
  String ->
  List Decl ->
  ObservedParts
observedParts brought among mid decls =
  let whole = readWhole among mid
  let kept = keptDecls among mid decls
  let imports = filter isImport kept
  let read = filter (decl => not (isImport decl)) kept
  let text =
    part =>
      renderSExp
        (unplaced
          mid
          (declsSExp
            (filter isImport (importsReadIn whole brought (imports ++ part))
              ++ part)))
  let typeNames = flatMap (decl => optionOr [] (typeAloneNames decl)) read
  let inBodies =
    if whole || isEmpty typeNames then
      omEmpty
    else
      atomsAmong
        (omFromNames typeNames omEmpty)
        (declsSExp (flatMap bodied read))
        omEmpty
  let typed =
    decl => match typeAloneNames decl
      Some names if not whole
        && not (any (name => omHasKey name inBodies) names) => Some names
      _ => None
  let mentions = flatMap declRefs read
  let mentioned = omFromNames mentions omEmpty
  let exported = omFromNames (directIn nsValues kept) omEmpty
  let defined =
    omFromNames
      (flatMap
        (decl => match bareDecl decl
          DTypeSig _ _ _ _ => []
          _ => valueNames decl)
        read)
      omEmpty
  let alone =
    decl => match bareDecl decl
      DTypeSig _ name _ _ if not whole
        && omHasKey name exported
        && not (omHasKey name defined)
        && not (omHasKey name mentioned) => Some name
      _ => None
  ObservedParts {
    opSigned =
      filterMap (decl => map (name => (name, text [decl])) (alone decl)) read,
    opTyped =
      filterMap
        (decl =>
          map
            (names => TypedPart {
              tpType = optionOr "" (typeName decl),
              tpNames = names,
              tpShown = ctorsShown decl,
              tpExported = typeExported decl,
              tpHeadless = derivesNone decl,
              tpText = text [decl],
            })
            (typed decl))
        read,
    opRest =
      text
        (filterMap
          (decl =>
            if isSome (alone decl) then
              None
            else if isSome (typed decl) then
              if derivesNone decl then None else Some (typeHead decl)
            else if whole then
              Some decl
            else
              Some (implPlain decl))
          read),
    opMentions = omKeys mentioned,
    opWords = omKeys (wordsOf (declsSExp (flatMap bodied read)) omEmpty),
  }

-- Whether a module of a program of the modules [among] reads every name of
-- module [mid], exported or not.  A test sibling does (`foo_test.mdk` beside
-- `foo.mdk`), and its id is its subject's with `_test` after it; a module of
-- that id that is not the sibling makes the text hold more, never less.
export
readWhole : OrdMap Unit -> String -> Bool
readWhole among mid = omHasKey "\{mid}_test" among

-- [observed] less each signature and definition of a name the module does not
-- export, unless a body an importer reads mentions the name, or the body of a
-- name so kept does.  Such a body is one `observedDecl` leaves: the type of an
-- exported definition with no signature comes from the names in its body, and
-- an impl that omits a method is given the interface's default, which may call
-- a function the module keeps to itself.
readByImporters : List Decl -> List Decl
readByImporters observed =
  let exported = omFromNames (directIn nsValues observed) omEmpty
  let isPrivate =
    decl => match valueNames decl
      [] => False
      names => not (any (name => omHasKey name exported) names)
  let private =
    fold
      (acc decl =>
        if isPrivate decl then
          fold
            (inner name =>
              omInsert name (decl :: optionOr [] (omLookup name inner)) inner)
            acc
            (valueNames decl)
        else
          acc)
      omEmpty
      observed
  let read =
    mentioned
      private
      (flatMap declRefs (filter (decl => not (isPrivate decl)) observed))
      omEmpty
  filter
    (decl =>
      not (isPrivate decl)
        || any (name => omHasKey name read) (valueNames decl))
    observed

-- [seen] with every name of [private] that [names] hold or that a declaration
-- of a name so found mentions.
mentioned : OrdMap (List Decl) -> List String -> OrdMap Unit -> OrdMap Unit
mentioned _ [] seen = seen
mentioned private (name :: rest) seen = match omLookup name private
  Some decls if not (omHasKey name seen) =>
    mentioned private (flatMap declRefs decls ++ rest) (omInsert name () seen)
  _ => mentioned private rest seen

-- The names a signature or a definition declares; none for any other
-- declaration.
valueNames : Decl -> List String
valueNames decl = match bareDecl decl
  DTypeSig _ name _ _ => [name]
  DFunDef _ name _ _ _ _ => [name]
  DLetGroup _ binds => map ((LetBind name _ _ _) => name) binds
  _ => []

zipDecls : List Decl -> List Decl -> List (Decl, Decl)
zipDecls (whole :: wholes) (headed :: headeds) =
  (whole, headed) :: zipDecls wholes headeds
zipDecls _ _ = []

-- What is read of a declaration, given it whole and as `declHeads` leaves it
-- with every function kept.  [signed] are the names with a signature and
-- [plain] those of them `plainlySigned` gives.
observedDecl : OrdMap Unit -> OrdMap Unit -> (Decl, Decl) -> Option Decl
observedDecl signed plain (whole, headed) = match bareDecl whole
  DFunDef _ name params _ _ _ if readsNoBody signed plain name params =>
    exportedHead whole
  DLetGroup _ _ => Some whole
  _ => Some headed

-- The head of the definition [whole] when the module writes `export` on it:
-- `observedDecl` leaves the definition of a signed function out, and its
-- signature need not carry the word.  The head holds the definition's
-- parameters, which no importer reads; a definition exported by its signature
-- has no head here.
exportedHead : Decl -> Option Decl
exportedHead whole =
  if declExportsIn
    nsValues
    (bareDecl whole) then match declHeads (_ => False) [whole]
    [headed] => Some headed
    _ => None
  else
    None

-- Whether an importer's check reads nothing of the definition of [name] with
-- the parameters [params].
readsNoBody : OrdMap Unit -> OrdMap Unit -> String -> List a -> Bool
readsNoBody signed plain name params =
  if isEmpty params then omHasKey name plain else omHasKey name signed

signedName : Decl -> List String
signedName decl = match bareDecl decl
  DTypeSig _ name _ _ => [name]
  _ => []

-- The name a signature that writes no context declares.  A use of such a name
-- takes no dictionary, so it is a value to its importers whatever its
-- definition is (`types/tc_groups.declaresUnconstrained`, which reads a
-- signature as `writesContext` does).
plainlySigned : Decl -> List String
plainlySigned decl = match bareDecl decl
  DTypeSig _ name ty _ if not (writesContext ty) => [name]
  _ => []

-- Whether a signature writes a context, at its head or under its effect row.
writesContext : Ty -> Bool
writesContext (TyConstrained _ _) = True
writesContext (TyEffect _ _ inner) = writesContext inner
writesContext _ = False

-- [tree] with each location and each binder or evidence id of module [mid]
-- replaced by one atom.  `frontend.ast_codec` writes a location as a file atom
-- and four numbers, or as `z`, and an id as the module atom and a number;
-- every other list starts with its constructor's tag, a number.
unplaced : String -> SExp -> SExp
unplaced _ (SList [SAtom file, SAtom a, SAtom b, SAtom c, SAtom d])
  | not (isNumber file) && all isNumber [a, b, c, d] = SAtom "z"
unplaced mid (SList [SAtom owner, SAtom n])
  | owner == mid && isNumber n = SAtom "b"
unplaced mid (SList items) = SList (map (unplaced mid) items)
unplaced _ (atom@(SAtom _)) = atom

isNumber : String -> Bool
isNumber text = isSome (stringToInt text)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Field" true) (mem "FunClause" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "LetBind" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "Ty" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "bareDecl" false) (mem "declAttrs" false) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "declExportsCtors" false) (mem "declExportsIn" false) (mem "directIn" false) (mem "nsTypes" false) (mem "nsValues" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "char") ((mem "isLower" false) (mem "isUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DTypeSig true "observedDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "observedDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EVar "observedText") (EVar "mid")) (EApp (EApp (EApp (EVar "observedRead") (EVar "among")) (EVar "mid")) (EVar "decls"))))
(DTypeSig true "observedRead" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "observedRead" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "readDecls") (EVar "omEmpty")) (EVar "among")) (EVar "mid")) (EVar "decls")))
(DTypeSig true "observedText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "observedText" ((PVar "mid") (PVar "read")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EVar "read")))))
(DTypeSig false "readDecls" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "readDecls" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EVar "importsReadIn") (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid"))) (EVar "brought")) (EApp (EApp (EApp (EVar "keptDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))))
(DTypeSig false "importsReadIn" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importsReadIn" ((PVar "whole") (PVar "brought") (PVar "decls")) (EIf (EVar "whole") (EVar "decls") (EApp (EApp (EVar "importsRead") (EVar "brought")) (EVar "decls"))))
(DTypeSig false "keptDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "keptDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "plainlySigned")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "observed") (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "observedDecl") (EVar "signed")) (EVar "plain"))) (EApp (EApp (EVar "zipDecls") (EVar "decls")) (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "True"))) (EVar "decls"))))) (DoExpr (EIf (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid")) (EVar "observed") (EApp (EVar "readByImporters") (EVar "observed"))))))
(DTypeSig false "importsRead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "importsRead" ((PVar "brought") (PVar "decls")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "flatMap") (EApp (EVar "listedNames") (EVar "brought"))) (EVar "decls"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EVar "decls") (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "decl"))))) (EVar "decls"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "atomsAmong") (EApp (EApp (EVar "omFromNames") (EVar "asked")) (EVar "omEmpty"))) (EApp (EVar "declsSExp") (EVar "others"))) (EVar "omEmpty"))) (DoLet false false (PVar "qualifiers") (EApp (EApp (EVar "omFromNames") (EApp (EVar "usedQualifiers") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "decl")) (EMatch (EVar "decl") (arm (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) (PVar "loc")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EVar "memberRead") (EVar "brought")) (EVar "written")) (EVar "path"))) (EVar "members"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "read")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "qualifierWritten") (EVar "qualifiers")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "members"))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "read"))) (EVar "loc"))))))) (arm PWild () (EApp (EVar "Some") (EVar "decl")))))) (EVar "decls"))))))))
(DTypeSig true "isImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImport" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DUse" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "qualifierWritten" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyCon "Bool"))))
(DFunDef false "qualifierWritten" ((PVar "qualifiers") (PVar "path")) (EMatch (EApp (EVar "derivedQualifier") (EVar "path")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "qualifiers"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "listedNames" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "listedNames" ((PVar "brought") (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "member")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "namesListed") (EVar "brought")) (EVar "path")) (EVar "member"))))) (EVar "members")))
(DFunDef false "listedNames" (PWild PWild) (EListLit))
(DTypeSig false "namesListed" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "namesListed" ((PVar "brought") (PVar "path") (PCon "UseMember" (PVar "name") (PCon "True") PWild (PVar "alias"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias")) (EVar "$sec$s")))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "broughtKey") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path"))) (EVar "name"))) (EVar "brought"))))
(DFunDef false "namesListed" (PWild PWild (PVar "member")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EListLit (EVar "name")))) (EApp (EVar "nameListed") (EVar "member"))))
(DTypeSig false "memberRead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "UseMember")))))))
(DFunDef false "memberRead" ((PVar "brought") (PVar "written") (PVar "path") (PAs "member" (PCon "UseMember" (PVar "name") (PCon "True") (PVar "loc") (PVar "alias")))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "broughtKey") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path"))) (EVar "name"))) (EVar "brought")) (arm (PCon "Some" (PVar "names")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "given")) (EApp (EApp (EVar "omHasKey") (EVar "given")) (EVar "written")))) (EVar "names")) (EApp (EVar "Some") (EVar "member")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias"))) (EVar "written")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "loc")) (EVar "alias"))) (EVar "None")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "member")))))
(DFunDef false "memberRead" (PWild (PVar "written") PWild (PVar "member")) (EMatch (EApp (EVar "nameListed") (EVar "member")) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "written")) (EApp (EVar "Some") (EVar "member")) (EVar "None"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "member")))))
(DTypeSig true "broughtNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "broughtNames" ((PVar "program")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "decl")) (EMatch (EApp (EVar "typeName") (EVar "decl")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "broughtKey") (EVar "mid")) (EVar "name"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "typeUseNames") (EVar "decl")))) (EVar "inner"))) (arm (PCon "None") () (EVar "inner"))))) (EVar "acc")) (EVar "decls")))) (EVar "omEmpty")) (EVar "program")))
(DTypeSig false "broughtKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "broughtKey" ((PVar "mid") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "typeName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "typeName" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataName" None)) true) () (EApp (EVar "Some") (EVar "dataName"))) (arm (PRec "DNewtype" ((rf "newtypeName" None)) true) () (EApp (EVar "Some") (EVar "newtypeName"))) (arm PWild () (EVar "None"))))
(DTypeSig false "typeUseNames" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typeUseNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataCtors" None) (rf "dataExtern" None)) true) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "dataExtern")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "dataCtors")))))) (EApp (EVar "Some") (EApp (EApp (EVar "flatMap") (ELam ((PCon "Variant" (PVar "ctor") (PVar "payload"))) (EBinOp "::" (EVar "ctor") (EMatch (EVar "payload") (arm (PCon "ConNamed" (PVar "fields") PWild) () (EApp (EApp (EVar "map") (ELam ((PCon "Field" (PVar "label") PWild)) (EVar "label"))) (EVar "fields"))) (arm (PCon "ConPos" PWild) () (EListLit)))))) (EVar "dataCtors")))) (arm (PRec "DNewtype" ((rf "newtypeCtor" None)) true) () (EApp (EVar "Some") (EListLit (EVar "newtypeCtor")))) (arm PWild () (EVar "None"))))
(DTypeSig true "typeAloneNames" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typeAloneNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataParams" (PList))) true) () (EApp (EVar "typeUseNames") (EVar "decl"))) (arm (PRec "DNewtype" ((rf "newtypeParams" (PList))) true) () (EApp (EVar "typeUseNames") (EVar "decl"))) (arm PWild () (EVar "None"))))
(DTypeSig false "ctorsShown" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "ctorsShown" ((PVar "decl")) (EApp (EVar "declExportsCtors") (EApp (EVar "bareDecl") (EVar "decl"))))
(DTypeSig false "typeExported" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "typeExported" ((PVar "decl")) (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EApp (EVar "bareDecl") (EVar "decl"))))
(DTypeSig false "derivesNone" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "derivesNone" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataDerives" None)) true) () (EApp (EVar "isEmpty") (EVar "dataDerives"))) (arm (PRec "DNewtype" ((rf "newtypeDerives" None)) true) () (EApp (EVar "isEmpty") (EVar "newtypeDerives"))) (arm PWild () (EVar "False"))))
(DTypeSig false "typeHead" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "typeHead" ((PVar "decl")) (EApp (EApp (EVar "underAttrs") (EVar "bareHead")) (EVar "decl")))
(DTypeSig false "bareHead" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareHead" ((PAs "d" (PRec "DData" () true))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EListLit)) (fa "dataCtorBinders" (EListLit)) (fa "dataCtorLocs" (EListLit)))))
(DFunDef false "bareHead" ((PAs "d" (PRec "DNewtype" () true))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeCtor" (ELit (LString ""))) (fa "newtypeCtorBinders" (EListLit)) (fa "newtypeFieldTy" (EApp (EVar "TyTuple") (EListLit))))))
(DFunDef false "bareHead" ((PVar "d")) (EVar "d"))
(DTypeSig false "underAttrs" (TyFun (TyFun (TyCon "Decl") (TyCon "Decl")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "underAttrs" ((PVar "change") (PVar "decl")) (EMatch (EApp (EVar "declAttrs") (EVar "decl")) (arm (PList) () (EApp (EVar "change") (EVar "decl"))) (arm (PVar "attrs") () (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "change") (EApp (EVar "bareDecl") (EVar "decl")))))))
(DTypeSig false "implPlain" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "implPlain" ((PVar "decl")) (EApp (EApp (EVar "underAttrs") (EVar "barePlain")) (EVar "decl")))
(DTypeSig false "barePlain" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "barePlain" ((PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EBlock (DoLet false false (PTuple (PVar "plain") PWild) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "kept") (PVar "seen")) (PAs "method" (PCon "ImplMethod" (PVar "name") (PVar "pats") (PVar "body")))) (EIf (EApp (EVar "isEmpty") (EVar "pats")) (ETuple (EBinOp "::" (EVar "method") (EVar "kept")) (EVar "seen")) (EBlock (DoLet false false (PVar "shape") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "pats"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "shape")) (EVar "seen")) (ETuple (EVar "kept") (EVar "seen")) (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "PWild"))) (EVar "pats"))) (EVar "body")) (EVar "kept")) (EApp (EApp (EApp (EVar "omInsert") (EVar "shape")) (ELit LUnit)) (EVar "seen"))))))))) (ETuple (EListLit) (EVar "omEmpty"))) (EVar "methods"))) (DoExpr (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EVar "reverse") (EVar "plain"))))))))
(DFunDef false "barePlain" ((PVar "d")) (EVar "d"))
(DTypeSig false "bodied" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "bodied" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) () (EListLit (EVar "decl"))) (arm (PCon "DLetGroup" PWild PWild) () (EListLit (EVar "decl"))) (arm (PRec "DImpl" ((rf "methods" None)) true) () (EApp (EVar "clausesAlone") (EApp (EApp (EVar "filterMap") (ELam ((PCon "ImplMethod" PWild (PVar "pats") (PVar "body"))) (EIf (EApp (EVar "isEmpty") (EVar "pats")) (EApp (EVar "Some") (EApp (EApp (EVar "FunClause") (EListLit)) (EVar "body"))) (EVar "None")))) (EVar "methods")))) (arm (PRec "DInterface" ((rf "methods" None)) true) () (EApp (EVar "clausesAlone") (EApp (EApp (EVar "flatMap") (ELam ((PVar "method")) (EMatch (EVar "method") (arm (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) () (EVar "clauses")) (arm PWild () (EListLit))))) (EVar "methods")))) (arm PWild () (EListLit))))
(DTypeSig false "clausesAlone" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "clausesAlone" ((PList)) (EListLit))
(DFunDef false "clausesAlone" ((PVar "clauses")) (EListLit (EApp (EApp (EVar "DLetGroup") (EVar "False")) (EListLit (EApp (EApp (EApp (EApp (EVar "LetBind") (ELit (LString ""))) (EVar "clauses")) (EVar "noDeclLoc")) (EVar "noBinderId"))))))
(DTypeSig false "nameListed" (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nameListed" ((PCon "UseMember" (PVar "name") (PCon "False") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "local") (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias"))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isLowerInitial") (EVar "name")) (EApp (EVar "isLowerInitial") (EVar "local"))) (EBinOp "&&" (EApp (EVar "isUpperInitial") (EVar "name")) (EApp (EVar "isUpperInitial") (EVar "local")))) (EApp (EVar "Some") (EVar "local")) (EVar "None")))))
(DFunDef false "nameListed" (PWild) (EVar "None"))
(DTypeSig false "isLowerInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLowerInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "isUpperInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "wordsOf" (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "wordsOf" ((PCon "SAtom" (PVar "text")) (PVar "found")) (EIf (EBinOp "||" (EApp (EVar "isLowerInitial") (EVar "text")) (EApp (EVar "isUpperInitial") (EVar "text"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "found")) (EVar "found")))
(DFunDef false "wordsOf" ((PCon "SList" (PVar "items")) (PVar "found")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "item")) (EApp (EApp (EVar "wordsOf") (EVar "item")) (EVar "acc")))) (EVar "found")) (EVar "items")))
(DTypeSig false "atomsAmong" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SAtom" (PVar "text")) (PVar "found")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "asked")) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "found")) (EVar "found")))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SList" (PVar "items")) (PVar "found")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "item")) (EApp (EApp (EApp (EVar "atomsAmong") (EVar "asked")) (EVar "item")) (EVar "acc")))) (EVar "found")) (EVar "items")))
(DData Public "TypedPart" () ((variant "TypedPart" (ConNamed (field "tpType" (TyCon "String")) (field "tpNames" (TyApp (TyCon "List") (TyCon "String"))) (field "tpShown" (TyCon "Bool")) (field "tpExported" (TyCon "Bool")) (field "tpHeadless" (TyCon "Bool")) (field "tpText" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "TypedPart")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TypedPart" ((rf "tpType" (PVar "$der$a0")) (rf "tpNames" (PVar "$der$a1")) (rf "tpShown" (PVar "$der$a2")) (rf "tpExported" (PVar "$der$a3")) (rf "tpHeadless" (PVar "$der$a4")) (rf "tpText" (PVar "$der$a5"))) false) (PRec "TypedPart" ((rf "tpType" (PVar "$der$b0")) (rf "tpNames" (PVar "$der$b1")) (rf "tpShown" (PVar "$der$b2")) (rf "tpExported" (PVar "$der$b3")) (rf "tpHeadless" (PVar "$der$b4")) (rf "tpText" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "TypedPart")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TypedPart" ((rf "tpType" (PVar "$der$a0")) (rf "tpNames" (PVar "$der$a1")) (rf "tpShown" (PVar "$der$a2")) (rf "tpExported" (PVar "$der$a3")) (rf "tpHeadless" (PVar "$der$a4")) (rf "tpText" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypedPart {")) (ELit (LString " tpType = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tpNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", tpShown = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tpExported = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", tpHeadless = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", tpText = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "ObservedParts" () ((variant "ObservedParts" (ConNamed (field "opSigned" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "opTyped" (TyApp (TyCon "List") (TyCon "TypedPart"))) (field "opRest" (TyCon "String")) (field "opMentions" (TyApp (TyCon "List") (TyCon "String"))) (field "opWords" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "observedParts" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ObservedParts"))))))
(DFunDef false "observedParts" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid"))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "keptDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "imports") (EApp (EApp (EVar "filter") (EVar "isImport")) (EVar "kept"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "decl"))))) (EVar "kept"))) (DoLet false false (PVar "text") (ELam ((PVar "part")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isImport")) (EApp (EApp (EApp (EVar "importsReadIn") (EVar "whole")) (EVar "brought")) (EBinOp "++" (EVar "imports") (EVar "part")))) (EVar "part"))))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "decl")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "typeAloneNames") (EVar "decl"))))) (EVar "read"))) (DoLet false false (PVar "inBodies") (EIf (EBinOp "||" (EVar "whole") (EApp (EVar "isEmpty") (EVar "typeNames"))) (EVar "omEmpty") (EApp (EApp (EApp (EVar "atomsAmong") (EApp (EApp (EVar "omFromNames") (EVar "typeNames")) (EVar "omEmpty"))) (EApp (EVar "declsSExp") (EApp (EApp (EVar "flatMap") (EVar "bodied")) (EVar "read")))) (EVar "omEmpty")))) (DoLet false false (PVar "typed") (ELam ((PVar "decl")) (EMatch (EApp (EVar "typeAloneNames") (EVar "decl")) (arm (PCon "Some" (PVar "names")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "inBodies")))) (EVar "names")))))) (EApp (EVar "Some") (EVar "names"))) (arm PWild () (EVar "None"))))) (DoLet false false (PVar "mentions") (EApp (EApp (EVar "flatMap") (EVar "declRefs")) (EVar "read"))) (DoLet false false (PVar "mentioned") (EApp (EApp (EVar "omFromNames") (EVar "mentions")) (EVar "omEmpty"))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "kept"))) (EVar "omEmpty"))) (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild PWild PWild PWild) () (EListLit)) (arm PWild () (EApp (EVar "valueNames") (EVar "decl")))))) (EVar "read"))) (EVar "omEmpty"))) (DoLet false false (PVar "alone") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "defined")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "mentioned")))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (DoExpr (ERecordCreate "ObservedParts" ((fa "opSigned" (EApp (EApp (EVar "filterMap") (ELam ((PVar "decl")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "text") (EListLit (EVar "decl")))))) (EApp (EVar "alone") (EVar "decl"))))) (EVar "read"))) (fa "opTyped" (EApp (EApp (EVar "filterMap") (ELam ((PVar "decl")) (EApp (EApp (EVar "map") (ELam ((PVar "names")) (ERecordCreate "TypedPart" ((fa "tpType" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "typeName") (EVar "decl")))) (fa "tpNames" (EVar "names")) (fa "tpShown" (EApp (EVar "ctorsShown") (EVar "decl"))) (fa "tpExported" (EApp (EVar "typeExported") (EVar "decl"))) (fa "tpHeadless" (EApp (EVar "derivesNone") (EVar "decl"))) (fa "tpText" (EApp (EVar "text") (EListLit (EVar "decl")))))))) (EApp (EVar "typed") (EVar "decl"))))) (EVar "read"))) (fa "opRest" (EApp (EVar "text") (EApp (EApp (EVar "filterMap") (ELam ((PVar "decl")) (EIf (EApp (EVar "isSome") (EApp (EVar "alone") (EVar "decl"))) (EVar "None") (EIf (EApp (EVar "isSome") (EApp (EVar "typed") (EVar "decl"))) (EIf (EApp (EVar "derivesNone") (EVar "decl")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "typeHead") (EVar "decl")))) (EIf (EVar "whole") (EApp (EVar "Some") (EVar "decl")) (EApp (EVar "Some") (EApp (EVar "implPlain") (EVar "decl")))))))) (EVar "read")))) (fa "opMentions" (EApp (EVar "omKeys") (EVar "mentioned"))) (fa "opWords" (EApp (EVar "omKeys") (EApp (EApp (EVar "wordsOf") (EApp (EVar "declsSExp") (EApp (EApp (EVar "flatMap") (EVar "bodied")) (EVar "read")))) (EVar "omEmpty")))))))))
(DTypeSig true "readWhole" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "readWhole" ((PVar "among") (PVar "mid")) (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "among")))
(DTypeSig false "readByImporters" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "readByImporters" ((PVar "observed")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "observed"))) (EVar "omEmpty"))) (DoLet false false (PVar "isPrivate") (ELam ((PVar "decl")) (EMatch (EApp (EVar "valueNames") (EVar "decl")) (arm (PList) () (EVar "False")) (arm (PVar "names") () (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported")))) (EVar "names"))))))) (DoLet false false (PVar "private") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "decl")) (EIf (EApp (EVar "isPrivate") (EVar "decl")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "decl") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "inner"))))) (EVar "inner")))) (EVar "acc")) (EApp (EVar "valueNames") (EVar "decl"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "observed"))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "mentioned") (EVar "private")) (EApp (EApp (EVar "flatMap") (EVar "declRefs")) (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isPrivate") (EVar "decl"))))) (EVar "observed")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isPrivate") (EVar "decl"))) (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "read")))) (EApp (EVar "valueNames") (EVar "decl")))))) (EVar "observed")))))
(DTypeSig false "mentioned" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "mentioned" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "mentioned" ((PVar "private") (PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "private")) (arm (PCon "Some" (PVar "decls")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen"))))) (EApp (EApp (EApp (EVar "mentioned") (EVar "private")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "declRefs")) (EVar "decls")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (arm PWild () (EApp (EApp (EApp (EVar "mentioned") (EVar "private")) (EVar "rest")) (EVar "seen")))))
(DTypeSig false "valueNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EVar "map") (ELam ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "binds"))) (arm PWild () (EListLit))))
(DTypeSig false "zipDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "zipDecls" ((PCons (PVar "whole") (PVar "wholes")) (PCons (PVar "headed") (PVar "headeds"))) (EBinOp "::" (ETuple (EVar "whole") (EVar "headed")) (EApp (EApp (EVar "zipDecls") (EVar "wholes")) (EVar "headeds"))))
(DFunDef false "zipDecls" (PWild PWild) (EListLit))
(DTypeSig false "observedDecl" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Decl") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))
(DFunDef false "observedDecl" ((PVar "signed") (PVar "plain") (PTuple (PVar "whole") (PVar "headed"))) (EMatch (EApp (EVar "bareDecl") (EVar "whole")) (arm (PCon "DFunDef" PWild (PVar "name") (PVar "params") PWild PWild PWild) ((GBool (EApp (EApp (EApp (EApp (EVar "readsNoBody") (EVar "signed")) (EVar "plain")) (EVar "name")) (EVar "params")))) (EApp (EVar "exportedHead") (EVar "whole"))) (arm (PCon "DLetGroup" PWild PWild) () (EApp (EVar "Some") (EVar "whole"))) (arm PWild () (EApp (EVar "Some") (EVar "headed")))))
(DTypeSig false "exportedHead" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Decl"))))
(DFunDef false "exportedHead" ((PVar "whole")) (EIf (EApp (EApp (EVar "declExportsIn") (EVar "nsValues")) (EApp (EVar "bareDecl") (EVar "whole"))) (EMatch (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "False"))) (EListLit (EVar "whole"))) (arm (PList (PVar "headed")) () (EApp (EVar "Some") (EVar "headed"))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig false "readsNoBody" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))))
(DFunDef false "readsNoBody" ((PVar "signed") (PVar "plain") (PVar "name") (PVar "params")) (EIf (EApp (EVar "isEmpty") (EVar "params")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "plain")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed"))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))
(DTypeSig false "plainlySigned" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plainlySigned" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) ((GBool (EApp (EVar "not") (EApp (EVar "writesContext") (EVar "ty"))))) (EListLit (EVar "name"))) (arm PWild () (EListLit))))
(DTypeSig false "writesContext" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "writesContext" ((PCon "TyConstrained" PWild PWild)) (EVar "True"))
(DFunDef false "writesContext" ((PCon "TyEffect" PWild PWild (PVar "inner"))) (EApp (EVar "writesContext") (EVar "inner")))
(DFunDef false "writesContext" (PWild) (EVar "False"))
(DTypeSig false "unplaced" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyCon "SExp"))))
(DFunDef false "unplaced" (PWild (PCon "SList" (PList (PCon "SAtom" (PVar "file")) (PCon "SAtom" (PVar "a")) (PCon "SAtom" (PVar "b")) (PCon "SAtom" (PVar "c")) (PCon "SAtom" (PVar "d"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNumber") (EVar "file"))) (EApp (EApp (EVar "all") (EVar "isNumber")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d")))) (EApp (EVar "SAtom") (ELit (LString "z"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "n"))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "owner") (EVar "mid")) (EApp (EVar "isNumber") (EVar "n"))) (EApp (EVar "SAtom") (ELit (LString "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PVar "items"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EApp (EVar "unplaced") (EVar "mid"))) (EVar "items"))))
(DFunDef false "unplaced" (PWild (PAs "atom" (PCon "SAtom" PWild))) (EVar "atom"))
(DTypeSig false "isNumber" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "text")) (EApp (EVar "isSome") (EApp (EVar "stringToInt") (EVar "text"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Field" true) (mem "FunClause" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "LetBind" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "Ty" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "bareDecl" false) (mem "declAttrs" false) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "declExportsCtors" false) (mem "declExportsIn" false) (mem "directIn" false) (mem "nsTypes" false) (mem "nsValues" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "char") ((mem "isLower" false) (mem "isUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DTypeSig true "observedDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "observedDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EVar "observedText") (EVar "mid")) (EApp (EApp (EApp (EVar "observedRead") (EVar "among")) (EVar "mid")) (EVar "decls"))))
(DTypeSig true "observedRead" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "observedRead" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "readDecls") (EVar "omEmpty")) (EVar "among")) (EVar "mid")) (EVar "decls")))
(DTypeSig true "observedText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "observedText" ((PVar "mid") (PVar "read")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EVar "read")))))
(DTypeSig false "readDecls" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "readDecls" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EVar "importsReadIn") (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid"))) (EVar "brought")) (EApp (EApp (EApp (EVar "keptDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))))
(DTypeSig false "importsReadIn" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importsReadIn" ((PVar "whole") (PVar "brought") (PVar "decls")) (EIf (EVar "whole") (EVar "decls") (EApp (EApp (EVar "importsRead") (EVar "brought")) (EVar "decls"))))
(DTypeSig false "keptDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "keptDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "plainlySigned")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "observed") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "observedDecl") (EVar "signed")) (EVar "plain"))) (EApp (EApp (EVar "zipDecls") (EVar "decls")) (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "True"))) (EVar "decls"))))) (DoExpr (EIf (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid")) (EVar "observed") (EApp (EVar "readByImporters") (EVar "observed"))))))
(DTypeSig false "importsRead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "importsRead" ((PVar "brought") (PVar "decls")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "listedNames") (EVar "brought"))) (EVar "decls"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EVar "decls") (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "decl"))))) (EVar "decls"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "atomsAmong") (EApp (EApp (EVar "omFromNames") (EVar "asked")) (EVar "omEmpty"))) (EApp (EVar "declsSExp") (EVar "others"))) (EVar "omEmpty"))) (DoLet false false (PVar "qualifiers") (EApp (EApp (EVar "omFromNames") (EApp (EVar "usedQualifiers") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "decl")) (EMatch (EVar "decl") (arm (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) (PVar "loc")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EVar "memberRead") (EVar "brought")) (EVar "written")) (EVar "path"))) (EVar "members"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "read")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "qualifierWritten") (EVar "qualifiers")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "members"))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "read"))) (EVar "loc"))))))) (arm PWild () (EApp (EVar "Some") (EVar "decl")))))) (EVar "decls"))))))))
(DTypeSig true "isImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImport" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DUse" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "qualifierWritten" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyCon "Bool"))))
(DFunDef false "qualifierWritten" ((PVar "qualifiers") (PVar "path")) (EMatch (EApp (EVar "derivedQualifier") (EVar "path")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "qualifiers"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "listedNames" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "listedNames" ((PVar "brought") (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "member")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "namesListed") (EVar "brought")) (EVar "path")) (EVar "member"))))) (EVar "members")))
(DFunDef false "listedNames" (PWild PWild) (EListLit))
(DTypeSig false "namesListed" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "namesListed" ((PVar "brought") (PVar "path") (PCon "UseMember" (PVar "name") (PCon "True") PWild (PVar "alias"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias")) (EVar "$sec$s")))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "broughtKey") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path"))) (EVar "name"))) (EVar "brought"))))
(DFunDef false "namesListed" (PWild PWild (PVar "member")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EListLit (EVar "name")))) (EApp (EVar "nameListed") (EVar "member"))))
(DTypeSig false "memberRead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "UseMember")))))))
(DFunDef false "memberRead" ((PVar "brought") (PVar "written") (PVar "path") (PAs "member" (PCon "UseMember" (PVar "name") (PCon "True") (PVar "loc") (PVar "alias")))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "broughtKey") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path"))) (EVar "name"))) (EVar "brought")) (arm (PCon "Some" (PVar "names")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "given")) (EApp (EApp (EVar "omHasKey") (EVar "given")) (EVar "written")))) (EVar "names")) (EApp (EVar "Some") (EVar "member")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias"))) (EVar "written")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "loc")) (EVar "alias"))) (EVar "None")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "member")))))
(DFunDef false "memberRead" (PWild (PVar "written") PWild (PVar "member")) (EMatch (EApp (EVar "nameListed") (EVar "member")) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "written")) (EApp (EVar "Some") (EVar "member")) (EVar "None"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "member")))))
(DTypeSig true "broughtNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "broughtNames" ((PVar "program")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "decl")) (EMatch (EApp (EVar "typeName") (EVar "decl")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "broughtKey") (EVar "mid")) (EVar "name"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "typeUseNames") (EVar "decl")))) (EVar "inner"))) (arm (PCon "None") () (EVar "inner"))))) (EVar "acc")) (EVar "decls")))) (EVar "omEmpty")) (EVar "program")))
(DTypeSig false "broughtKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "broughtKey" ((PVar "mid") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "typeName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "typeName" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataName" None)) true) () (EApp (EVar "Some") (EVar "dataName"))) (arm (PRec "DNewtype" ((rf "newtypeName" None)) true) () (EApp (EVar "Some") (EVar "newtypeName"))) (arm PWild () (EVar "None"))))
(DTypeSig false "typeUseNames" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typeUseNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataCtors" None) (rf "dataExtern" None)) true) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "dataExtern")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "dataCtors")))))) (EApp (EVar "Some") (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "Variant" (PVar "ctor") (PVar "payload"))) (EBinOp "::" (EVar "ctor") (EMatch (EVar "payload") (arm (PCon "ConNamed" (PVar "fields") PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PCon "Field" (PVar "label") PWild)) (EVar "label"))) (EVar "fields"))) (arm (PCon "ConPos" PWild) () (EListLit)))))) (EVar "dataCtors")))) (arm (PRec "DNewtype" ((rf "newtypeCtor" None)) true) () (EApp (EVar "Some") (EListLit (EVar "newtypeCtor")))) (arm PWild () (EVar "None"))))
(DTypeSig true "typeAloneNames" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typeAloneNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataParams" (PList))) true) () (EApp (EVar "typeUseNames") (EVar "decl"))) (arm (PRec "DNewtype" ((rf "newtypeParams" (PList))) true) () (EApp (EVar "typeUseNames") (EVar "decl"))) (arm PWild () (EVar "None"))))
(DTypeSig false "ctorsShown" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "ctorsShown" ((PVar "decl")) (EApp (EVar "declExportsCtors") (EApp (EVar "bareDecl") (EVar "decl"))))
(DTypeSig false "typeExported" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "typeExported" ((PVar "decl")) (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EApp (EVar "bareDecl") (EVar "decl"))))
(DTypeSig false "derivesNone" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "derivesNone" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DData" ((rf "dataDerives" None)) true) () (EApp (EMethodRef "isEmpty") (EVar "dataDerives"))) (arm (PRec "DNewtype" ((rf "newtypeDerives" None)) true) () (EApp (EMethodRef "isEmpty") (EVar "newtypeDerives"))) (arm PWild () (EVar "False"))))
(DTypeSig false "typeHead" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "typeHead" ((PVar "decl")) (EApp (EApp (EVar "underAttrs") (EVar "bareHead")) (EVar "decl")))
(DTypeSig false "bareHead" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareHead" ((PAs "d" (PRec "DData" () true))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EListLit)) (fa "dataCtorBinders" (EListLit)) (fa "dataCtorLocs" (EListLit)))))
(DFunDef false "bareHead" ((PAs "d" (PRec "DNewtype" () true))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeCtor" (ELit (LString ""))) (fa "newtypeCtorBinders" (EListLit)) (fa "newtypeFieldTy" (EApp (EVar "TyTuple") (EListLit))))))
(DFunDef false "bareHead" ((PVar "d")) (EVar "d"))
(DTypeSig false "underAttrs" (TyFun (TyFun (TyCon "Decl") (TyCon "Decl")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "underAttrs" ((PVar "change") (PVar "decl")) (EMatch (EApp (EVar "declAttrs") (EVar "decl")) (arm (PList) () (EApp (EVar "change") (EVar "decl"))) (arm (PVar "attrs") () (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "change") (EApp (EVar "bareDecl") (EVar "decl")))))))
(DTypeSig false "implPlain" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "implPlain" ((PVar "decl")) (EApp (EApp (EVar "underAttrs") (EVar "barePlain")) (EVar "decl")))
(DTypeSig false "barePlain" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "barePlain" ((PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EBlock (DoLet false false (PTuple (PVar "plain") PWild) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "kept") (PVar "seen")) (PAs "method" (PCon "ImplMethod" (PVar "name") (PVar "pats") (PVar "body")))) (EIf (EApp (EMethodRef "isEmpty") (EVar "pats")) (ETuple (EBinOp "::" (EVar "method") (EVar "kept")) (EVar "seen")) (EBlock (DoLet false false (PVar "shape") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "pats"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "shape")) (EVar "seen")) (ETuple (EVar "kept") (EVar "seen")) (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "PWild"))) (EVar "pats"))) (EVar "body")) (EVar "kept")) (EApp (EApp (EApp (EVar "omInsert") (EVar "shape")) (ELit LUnit)) (EVar "seen"))))))))) (ETuple (EListLit) (EVar "omEmpty"))) (EVar "methods"))) (DoExpr (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EVar "reverse") (EVar "plain"))))))))
(DFunDef false "barePlain" ((PVar "d")) (EVar "d"))
(DTypeSig false "bodied" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "bodied" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) () (EListLit (EVar "decl"))) (arm (PCon "DLetGroup" PWild PWild) () (EListLit (EVar "decl"))) (arm (PRec "DImpl" ((rf "methods" None)) true) () (EApp (EVar "clausesAlone") (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "ImplMethod" PWild (PVar "pats") (PVar "body"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "pats")) (EApp (EVar "Some") (EApp (EApp (EVar "FunClause") (EListLit)) (EVar "body"))) (EVar "None")))) (EVar "methods")))) (arm (PRec "DInterface" ((rf "methods" None)) true) () (EApp (EVar "clausesAlone") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "method")) (EMatch (EVar "method") (arm (PCon "IfaceMethod" PWild PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild) () (EVar "clauses")) (arm PWild () (EListLit))))) (EVar "methods")))) (arm PWild () (EListLit))))
(DTypeSig false "clausesAlone" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "clausesAlone" ((PList)) (EListLit))
(DFunDef false "clausesAlone" ((PVar "clauses")) (EListLit (EApp (EApp (EVar "DLetGroup") (EVar "False")) (EListLit (EApp (EApp (EApp (EApp (EVar "LetBind") (ELit (LString ""))) (EVar "clauses")) (EVar "noDeclLoc")) (EVar "noBinderId"))))))
(DTypeSig false "nameListed" (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nameListed" ((PCon "UseMember" (PVar "name") (PCon "False") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "local") (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias"))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isLowerInitial") (EVar "name")) (EApp (EVar "isLowerInitial") (EVar "local"))) (EBinOp "&&" (EApp (EVar "isUpperInitial") (EVar "name")) (EApp (EVar "isUpperInitial") (EVar "local")))) (EApp (EVar "Some") (EVar "local")) (EVar "None")))))
(DFunDef false "nameListed" (PWild) (EVar "None"))
(DTypeSig false "isLowerInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLowerInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "isUpperInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "wordsOf" (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "wordsOf" ((PCon "SAtom" (PVar "text")) (PVar "found")) (EIf (EBinOp "||" (EApp (EVar "isLowerInitial") (EVar "text")) (EApp (EVar "isUpperInitial") (EVar "text"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "found")) (EVar "found")))
(DFunDef false "wordsOf" ((PCon "SList" (PVar "items")) (PVar "found")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "item")) (EApp (EApp (EVar "wordsOf") (EVar "item")) (EVar "acc")))) (EVar "found")) (EVar "items")))
(DTypeSig false "atomsAmong" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SAtom" (PVar "text")) (PVar "found")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "asked")) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "found")) (EVar "found")))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SList" (PVar "items")) (PVar "found")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "item")) (EApp (EApp (EApp (EVar "atomsAmong") (EVar "asked")) (EVar "item")) (EVar "acc")))) (EVar "found")) (EVar "items")))
(DData Public "TypedPart" () ((variant "TypedPart" (ConNamed (field "tpType" (TyCon "String")) (field "tpNames" (TyApp (TyCon "List") (TyCon "String"))) (field "tpShown" (TyCon "Bool")) (field "tpExported" (TyCon "Bool")) (field "tpHeadless" (TyCon "Bool")) (field "tpText" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "TypedPart")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TypedPart" ((rf "tpType" (PVar "$der$a0")) (rf "tpNames" (PVar "$der$a1")) (rf "tpShown" (PVar "$der$a2")) (rf "tpExported" (PVar "$der$a3")) (rf "tpHeadless" (PVar "$der$a4")) (rf "tpText" (PVar "$der$a5"))) false) (PRec "TypedPart" ((rf "tpType" (PVar "$der$b0")) (rf "tpNames" (PVar "$der$b1")) (rf "tpShown" (PVar "$der$b2")) (rf "tpExported" (PVar "$der$b3")) (rf "tpHeadless" (PVar "$der$b4")) (rf "tpText" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "TypedPart")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TypedPart" ((rf "tpType" (PVar "$der$a0")) (rf "tpNames" (PVar "$der$a1")) (rf "tpShown" (PVar "$der$a2")) (rf "tpExported" (PVar "$der$a3")) (rf "tpHeadless" (PVar "$der$a4")) (rf "tpText" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypedPart {")) (ELit (LString " tpType = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tpNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", tpShown = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tpExported = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", tpHeadless = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", tpText = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "ObservedParts" () ((variant "ObservedParts" (ConNamed (field "opSigned" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "opTyped" (TyApp (TyCon "List") (TyCon "TypedPart"))) (field "opRest" (TyCon "String")) (field "opMentions" (TyApp (TyCon "List") (TyCon "String"))) (field "opWords" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "observedParts" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ObservedParts"))))))
(DFunDef false "observedParts" ((PVar "brought") (PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid"))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "keptDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "imports") (EApp (EApp (EMethodRef "filter") (EVar "isImport")) (EVar "kept"))) (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "decl"))))) (EVar "kept"))) (DoLet false false (PVar "text") (ELam ((PVar "part")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isImport")) (EApp (EApp (EApp (EVar "importsReadIn") (EVar "whole")) (EVar "brought")) (EBinOp "++" (EVar "imports") (EVar "part")))) (EVar "part"))))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "decl")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "typeAloneNames") (EVar "decl"))))) (EVar "read"))) (DoLet false false (PVar "inBodies") (EIf (EBinOp "||" (EVar "whole") (EApp (EMethodRef "isEmpty") (EVar "typeNames"))) (EVar "omEmpty") (EApp (EApp (EApp (EVar "atomsAmong") (EApp (EApp (EVar "omFromNames") (EVar "typeNames")) (EVar "omEmpty"))) (EApp (EVar "declsSExp") (EApp (EApp (EDictApp "flatMap") (EVar "bodied")) (EVar "read")))) (EVar "omEmpty")))) (DoLet false false (PVar "typed") (ELam ((PVar "decl")) (EMatch (EApp (EVar "typeAloneNames") (EVar "decl")) (arm (PCon "Some" (PVar "names")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "inBodies")))) (EVar "names")))))) (EApp (EVar "Some") (EVar "names"))) (arm PWild () (EVar "None"))))) (DoLet false false (PVar "mentions") (EApp (EApp (EDictApp "flatMap") (EVar "declRefs")) (EVar "read"))) (DoLet false false (PVar "mentioned") (EApp (EApp (EVar "omFromNames") (EVar "mentions")) (EVar "omEmpty"))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "kept"))) (EVar "omEmpty"))) (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild PWild PWild PWild) () (EListLit)) (arm PWild () (EApp (EVar "valueNames") (EVar "decl")))))) (EVar "read"))) (EVar "omEmpty"))) (DoLet false false (PVar "alone") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "defined")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "mentioned")))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (DoExpr (ERecordCreate "ObservedParts" ((fa "opSigned" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "decl")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "text") (EListLit (EVar "decl")))))) (EApp (EVar "alone") (EVar "decl"))))) (EVar "read"))) (fa "opTyped" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "decl")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "names")) (ERecordCreate "TypedPart" ((fa "tpType" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "typeName") (EVar "decl")))) (fa "tpNames" (EVar "names")) (fa "tpShown" (EApp (EVar "ctorsShown") (EVar "decl"))) (fa "tpExported" (EApp (EVar "typeExported") (EVar "decl"))) (fa "tpHeadless" (EApp (EVar "derivesNone") (EVar "decl"))) (fa "tpText" (EApp (EVar "text") (EListLit (EVar "decl")))))))) (EApp (EVar "typed") (EVar "decl"))))) (EVar "read"))) (fa "opRest" (EApp (EVar "text") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "decl")) (EIf (EApp (EVar "isSome") (EApp (EVar "alone") (EVar "decl"))) (EVar "None") (EIf (EApp (EVar "isSome") (EApp (EVar "typed") (EVar "decl"))) (EIf (EApp (EVar "derivesNone") (EVar "decl")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "typeHead") (EVar "decl")))) (EIf (EVar "whole") (EApp (EVar "Some") (EVar "decl")) (EApp (EVar "Some") (EApp (EVar "implPlain") (EVar "decl")))))))) (EVar "read")))) (fa "opMentions" (EApp (EVar "omKeys") (EVar "mentioned"))) (fa "opWords" (EApp (EVar "omKeys") (EApp (EApp (EVar "wordsOf") (EApp (EVar "declsSExp") (EApp (EApp (EDictApp "flatMap") (EVar "bodied")) (EVar "read")))) (EVar "omEmpty")))))))))
(DTypeSig true "readWhole" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "readWhole" ((PVar "among") (PVar "mid")) (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "among")))
(DTypeSig false "readByImporters" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "readByImporters" ((PVar "observed")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "observed"))) (EVar "omEmpty"))) (DoLet false false (PVar "isPrivate") (ELam ((PVar "decl")) (EMatch (EApp (EVar "valueNames") (EVar "decl")) (arm (PList) () (EVar "False")) (arm (PVar "names") () (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported")))) (EVar "names"))))))) (DoLet false false (PVar "private") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "decl")) (EIf (EApp (EVar "isPrivate") (EVar "decl")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "decl") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "inner"))))) (EVar "inner")))) (EVar "acc")) (EApp (EVar "valueNames") (EVar "decl"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "observed"))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "mentioned") (EVar "private")) (EApp (EApp (EDictApp "flatMap") (EVar "declRefs")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isPrivate") (EVar "decl"))))) (EVar "observed")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isPrivate") (EVar "decl"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "read")))) (EApp (EVar "valueNames") (EVar "decl")))))) (EVar "observed")))))
(DTypeSig false "mentioned" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "mentioned" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "mentioned" ((PVar "private") (PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "private")) (arm (PCon "Some" (PVar "decls")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen"))))) (EApp (EApp (EApp (EVar "mentioned") (EVar "private")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "declRefs")) (EVar "decls")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (arm PWild () (EApp (EApp (EApp (EVar "mentioned") (EVar "private")) (EVar "rest")) (EVar "seen")))))
(DTypeSig false "valueNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EMethodRef "map") (ELam ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "binds"))) (arm PWild () (EListLit))))
(DTypeSig false "zipDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "zipDecls" ((PCons (PVar "whole") (PVar "wholes")) (PCons (PVar "headed") (PVar "headeds"))) (EBinOp "::" (ETuple (EVar "whole") (EVar "headed")) (EApp (EApp (EVar "zipDecls") (EVar "wholes")) (EVar "headeds"))))
(DFunDef false "zipDecls" (PWild PWild) (EListLit))
(DTypeSig false "observedDecl" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Decl") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))
(DFunDef false "observedDecl" ((PVar "signed") (PVar "plain") (PTuple (PVar "whole") (PVar "headed"))) (EMatch (EApp (EVar "bareDecl") (EVar "whole")) (arm (PCon "DFunDef" PWild (PVar "name") (PVar "params") PWild PWild PWild) ((GBool (EApp (EApp (EApp (EApp (EVar "readsNoBody") (EVar "signed")) (EVar "plain")) (EVar "name")) (EVar "params")))) (EApp (EVar "exportedHead") (EVar "whole"))) (arm (PCon "DLetGroup" PWild PWild) () (EApp (EVar "Some") (EVar "whole"))) (arm PWild () (EApp (EVar "Some") (EVar "headed")))))
(DTypeSig false "exportedHead" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Decl"))))
(DFunDef false "exportedHead" ((PVar "whole")) (EIf (EApp (EApp (EVar "declExportsIn") (EVar "nsValues")) (EApp (EVar "bareDecl") (EVar "whole"))) (EMatch (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "False"))) (EListLit (EVar "whole"))) (arm (PList (PVar "headed")) () (EApp (EVar "Some") (EVar "headed"))) (arm PWild () (EVar "None"))) (EVar "None")))
(DTypeSig false "readsNoBody" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))))
(DFunDef false "readsNoBody" ((PVar "signed") (PVar "plain") (PVar "name") (PVar "params")) (EIf (EApp (EMethodRef "isEmpty") (EVar "params")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "plain")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed"))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))
(DTypeSig false "plainlySigned" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plainlySigned" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) ((GBool (EApp (EVar "not") (EApp (EVar "writesContext") (EVar "ty"))))) (EListLit (EVar "name"))) (arm PWild () (EListLit))))
(DTypeSig false "writesContext" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "writesContext" ((PCon "TyConstrained" PWild PWild)) (EVar "True"))
(DFunDef false "writesContext" ((PCon "TyEffect" PWild PWild (PVar "inner"))) (EApp (EVar "writesContext") (EVar "inner")))
(DFunDef false "writesContext" (PWild) (EVar "False"))
(DTypeSig false "unplaced" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyCon "SExp"))))
(DFunDef false "unplaced" (PWild (PCon "SList" (PList (PCon "SAtom" (PVar "file")) (PCon "SAtom" (PVar "a")) (PCon "SAtom" (PVar "b")) (PCon "SAtom" (PVar "c")) (PCon "SAtom" (PVar "d"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNumber") (EVar "file"))) (EApp (EApp (EDictApp "all") (EVar "isNumber")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d")))) (EApp (EVar "SAtom") (ELit (LString "z"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "n"))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "owner") (EVar "mid")) (EApp (EVar "isNumber") (EVar "n"))) (EApp (EVar "SAtom") (ELit (LString "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PVar "items"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EApp (EVar "unplaced") (EVar "mid"))) (EVar "items"))))
(DFunDef false "unplaced" (PWild (PAs "atom" (PCon "SAtom" PWild))) (EVar "atom"))
(DTypeSig false "isNumber" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "text")) (EApp (EVar "isSome") (EApp (EVar "stringToInt") (EVar "text"))))
