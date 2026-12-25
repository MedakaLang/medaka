# META
source_lines=307
stages=DESUGAR,MARK
# SOURCE
-- What another module reads of a module's declarations, as text: the part of a
-- module that a change must reach for its importers to be checked or lowered
-- again.

import frontend.ast.{
  Decl(..), LetBind(..), Ty(..), UseMember(..), UsePath(..), bareDecl
}
import frontend.ast_codec.{declsSExp}
import frontend.decl_heads.{declHeads}
import frontend.marker.{declRefs}
import frontend.visibility.{directIn, nsValues}
import frontend.import_qualifier.{derivedQualifier, usedQualifiers}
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
-- those a declaration it reads writes (`importsRead`).
export
observedDecls : OrdMap Unit -> String -> List Decl -> String
observedDecls among mid decls =
  renderSExp (unplaced mid (declsSExp (readDecls among mid decls)))

-- The declarations `observedDecls` writes.
readDecls : OrdMap Unit -> String -> List Decl -> List Decl
readDecls among mid decls =
  let signed = omFromNames (flatMap signedName decls) omEmpty
  let plain = omFromNames (flatMap plainlySigned decls) omEmpty
  let observed =
    filterMap
      (observedDecl signed plain)
      (zipDecls decls (declHeads (_ => True) decls))
  importsRead (if readWhole among mid then
    observed
  else
    readByImporters observed)

-- [decls] with each import that is not re-exported listing, of the names it
-- gives one by one, those another of [decls] writes, and without an import of
-- names that is left with none.  A module's import says to another module how
-- the names in the declarations read of it resolve; a function or a type it
-- imports for the bodies nobody else reads says nothing.  Which modules it
-- sees is no part of that: a reader is keyed on the modules it sees by their
-- names (`driver.interface_files.observedFileKeys`,
-- `tools.emit_units.weakKey`).  A member written `T(..)` stays listed, written
-- or not: the constructors it brings are decided by what the imported module
-- exports (`frontend.visibility.expandMemberNames`).  An import whose
-- qualifier a declaration writes stays, with the members left.
importsRead : List Decl -> List Decl
importsRead decls =
  let asked = flatMap listedNames decls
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
          let read =
            filter
              (member => match nameListed member
                Some name => omHasKey name written
                None => True)
              members
          if isEmpty read
            && not (isEmpty members)
            && not (qualifierWritten qualifiers (UseGroup path members)) then
            None
          else
            Some (DUse False (UseGroup path read) loc)
        _ => Some decl)
      decls

isImport : Decl -> Bool
isImport decl = match bareDecl decl
  DUse _ _ _ => True
  _ => False

-- Whether [path] derives a qualifier among [qualifiers].
qualifierWritten : OrdMap Unit -> UsePath -> Bool
qualifierWritten qualifiers path = match derivedQualifier path
  Some q => omHasKey q qualifiers
  None => False

-- The names a private import of names gives one by one, each as the module
-- writes it: a function or a value, and a type, an interface or an effect
-- label listed without `(..)`.
listedNames : Decl -> List String
listedNames (DUse False (UseGroup _ members) _) = filterMap nameListed members
listedNames _ = []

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

-- [found] with each atom of [tree] that [asked] holds.
atomsAmong : OrdMap Unit -> SExp -> OrdMap Unit -> OrdMap Unit
atomsAmong asked (SAtom text) found =
  if omHasKey text asked then omInsert text () found else found
atomsAmong asked (SList items) found =
  fold (acc item => atomsAmong asked item acc) found items

-- What `observedDecls` holds, with some signatures taken out of it one by one.
public export data ObservedParts = ObservedParts {
  -- each signature that stands alone, by its function's name
  opSigned : List (String, String),
  -- the text of everything else
  opRest : String,
  -- the names the bodies in `opRest` mention
  opMentions : List String,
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
export
observedParts : OrdMap Unit -> String -> List Decl -> ObservedParts
observedParts among mid decls =
  let text = part => renderSExp (unplaced mid (declsSExp part))
  let whole = readWhole among mid
  let read = readDecls among mid decls
  let mentions = flatMap declRefs read
  let mentioned = omFromNames mentions omEmpty
  let exported = omFromNames (directIn nsValues read) omEmpty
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
    opRest = text (filter (decl => isNone (alone decl)) read),
    opMentions = omKeys mentioned,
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
  DFunDef _ name params _ _ _ if readsNoBody signed plain name params => None
  DLetGroup _ _ => Some whole
  _ => Some headed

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
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "LetBind" true) (mem "Ty" true) (mem "UseMember" true) (mem "UsePath" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false))))
(DUse false (UseGroup ("support" "char") ((mem "isLower" false) (mem "isUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DTypeSig true "observedDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "observedDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EApp (EApp (EApp (EVar "readDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))))))
(DTypeSig false "readDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "readDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "plainlySigned")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "observed") (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "observedDecl") (EVar "signed")) (EVar "plain"))) (EApp (EApp (EVar "zipDecls") (EVar "decls")) (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "True"))) (EVar "decls"))))) (DoExpr (EApp (EVar "importsRead") (EIf (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid")) (EVar "observed") (EApp (EVar "readByImporters") (EVar "observed")))))))
(DTypeSig false "importsRead" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "importsRead" ((PVar "decls")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "flatMap") (EVar "listedNames")) (EVar "decls"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "asked")) (EVar "decls") (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "decl"))))) (EVar "decls"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "atomsAmong") (EApp (EApp (EVar "omFromNames") (EVar "asked")) (EVar "omEmpty"))) (EApp (EVar "declsSExp") (EVar "others"))) (EVar "omEmpty"))) (DoLet false false (PVar "qualifiers") (EApp (EApp (EVar "omFromNames") (EApp (EVar "usedQualifiers") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "decl")) (EMatch (EVar "decl") (arm (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) (PVar "loc")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "filter") (ELam ((PVar "member")) (EMatch (EApp (EVar "nameListed") (EVar "member")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "written"))) (arm (PCon "None") () (EVar "True"))))) (EVar "members"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "read")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "qualifierWritten") (EVar "qualifiers")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "members"))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "read"))) (EVar "loc"))))))) (arm PWild () (EApp (EVar "Some") (EVar "decl")))))) (EVar "decls"))))))))
(DTypeSig false "isImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImport" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DUse" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "qualifierWritten" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyCon "Bool"))))
(DFunDef false "qualifierWritten" ((PVar "qualifiers") (PVar "path")) (EMatch (EApp (EVar "derivedQualifier") (EVar "path")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "qualifiers"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "listedNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "listedNames" ((PCon "DUse" (PCon "False") (PCon "UseGroup" PWild (PVar "members")) PWild)) (EApp (EApp (EVar "filterMap") (EVar "nameListed")) (EVar "members")))
(DFunDef false "listedNames" (PWild) (EListLit))
(DTypeSig false "nameListed" (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nameListed" ((PCon "UseMember" (PVar "name") (PCon "False") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "local") (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias"))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isLowerInitial") (EVar "name")) (EApp (EVar "isLowerInitial") (EVar "local"))) (EBinOp "&&" (EApp (EVar "isUpperInitial") (EVar "name")) (EApp (EVar "isUpperInitial") (EVar "local")))) (EApp (EVar "Some") (EVar "local")) (EVar "None")))))
(DFunDef false "nameListed" (PWild) (EVar "None"))
(DTypeSig false "isLowerInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLowerInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "isUpperInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "atomsAmong" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SAtom" (PVar "text")) (PVar "found")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "asked")) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "found")) (EVar "found")))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SList" (PVar "items")) (PVar "found")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "item")) (EApp (EApp (EApp (EVar "atomsAmong") (EVar "asked")) (EVar "item")) (EVar "acc")))) (EVar "found")) (EVar "items")))
(DData Public "ObservedParts" () ((variant "ObservedParts" (ConNamed (field "opSigned" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "opRest" (TyCon "String")) (field "opMentions" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "observedParts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ObservedParts")))))
(DFunDef false "observedParts" ((PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "text") (ELam ((PVar "part")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EVar "part")))))) (DoLet false false (PVar "whole") (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid"))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "mentions") (EApp (EApp (EVar "flatMap") (EVar "declRefs")) (EVar "read"))) (DoLet false false (PVar "mentioned") (EApp (EApp (EVar "omFromNames") (EVar "mentions")) (EVar "omEmpty"))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "read"))) (EVar "omEmpty"))) (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild PWild PWild PWild) () (EListLit)) (arm PWild () (EApp (EVar "valueNames") (EVar "decl")))))) (EVar "read"))) (EVar "omEmpty"))) (DoLet false false (PVar "alone") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "defined")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "mentioned")))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (DoExpr (ERecordCreate "ObservedParts" ((fa "opSigned" (EApp (EApp (EVar "filterMap") (ELam ((PVar "decl")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "text") (EListLit (EVar "decl")))))) (EApp (EVar "alone") (EVar "decl"))))) (EVar "read"))) (fa "opRest" (EApp (EVar "text") (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EApp (EVar "isNone") (EApp (EVar "alone") (EVar "decl"))))) (EVar "read")))) (fa "opMentions" (EApp (EVar "omKeys") (EVar "mentioned"))))))))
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
(DFunDef false "observedDecl" ((PVar "signed") (PVar "plain") (PTuple (PVar "whole") (PVar "headed"))) (EMatch (EApp (EVar "bareDecl") (EVar "whole")) (arm (PCon "DFunDef" PWild (PVar "name") (PVar "params") PWild PWild PWild) ((GBool (EApp (EApp (EApp (EApp (EVar "readsNoBody") (EVar "signed")) (EVar "plain")) (EVar "name")) (EVar "params")))) (EVar "None")) (arm (PCon "DLetGroup" PWild PWild) () (EApp (EVar "Some") (EVar "whole"))) (arm PWild () (EApp (EVar "Some") (EVar "headed")))))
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
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "LetBind" true) (mem "Ty" true) (mem "UseMember" true) (mem "UsePath" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false))))
(DUse false (UseGroup ("support" "char") ((mem "isLower" false) (mem "isUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DTypeSig true "observedDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "observedDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EApp (EApp (EApp (EVar "readDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))))))
(DTypeSig false "readDecls" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "readDecls" ((PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "plainlySigned")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "observed") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "observedDecl") (EVar "signed")) (EVar "plain"))) (EApp (EApp (EVar "zipDecls") (EVar "decls")) (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "True"))) (EVar "decls"))))) (DoExpr (EApp (EVar "importsRead") (EIf (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid")) (EVar "observed") (EApp (EVar "readByImporters") (EVar "observed")))))))
(DTypeSig false "importsRead" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "importsRead" ((PVar "decls")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EDictApp "flatMap") (EVar "listedNames")) (EVar "decls"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "asked")) (EVar "decls") (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "decl"))))) (EVar "decls"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "atomsAmong") (EApp (EApp (EVar "omFromNames") (EVar "asked")) (EVar "omEmpty"))) (EApp (EVar "declsSExp") (EVar "others"))) (EVar "omEmpty"))) (DoLet false false (PVar "qualifiers") (EApp (EApp (EVar "omFromNames") (EApp (EVar "usedQualifiers") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "decl")) (EMatch (EVar "decl") (arm (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) (PVar "loc")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "member")) (EMatch (EApp (EVar "nameListed") (EVar "member")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "written"))) (arm (PCon "None") () (EVar "True"))))) (EVar "members"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "read")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "qualifierWritten") (EVar "qualifiers")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "members"))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EVar "read"))) (EVar "loc"))))))) (arm PWild () (EApp (EVar "Some") (EVar "decl")))))) (EVar "decls"))))))))
(DTypeSig false "isImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImport" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DUse" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "qualifierWritten" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyCon "Bool"))))
(DFunDef false "qualifierWritten" ((PVar "qualifiers") (PVar "path")) (EMatch (EApp (EVar "derivedQualifier") (EVar "path")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "qualifiers"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "listedNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "listedNames" ((PCon "DUse" (PCon "False") (PCon "UseGroup" PWild (PVar "members")) PWild)) (EApp (EApp (EMethodRef "filterMap") (EVar "nameListed")) (EVar "members")))
(DFunDef false "listedNames" (PWild) (EListLit))
(DTypeSig false "nameListed" (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nameListed" ((PCon "UseMember" (PVar "name") (PCon "False") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "local") (EApp (EApp (EVar "optionOr") (EVar "name")) (EVar "alias"))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isLowerInitial") (EVar "name")) (EApp (EVar "isLowerInitial") (EVar "local"))) (EBinOp "&&" (EApp (EVar "isUpperInitial") (EVar "name")) (EApp (EVar "isUpperInitial") (EVar "local")))) (EApp (EVar "Some") (EVar "local")) (EVar "None")))))
(DFunDef false "nameListed" (PWild) (EVar "None"))
(DTypeSig false "isLowerInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLowerInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "isUpperInitial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isUpperInitial" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig false "atomsAmong" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SAtom" (PVar "text")) (PVar "found")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "asked")) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "found")) (EVar "found")))
(DFunDef false "atomsAmong" ((PVar "asked") (PCon "SList" (PVar "items")) (PVar "found")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "item")) (EApp (EApp (EApp (EVar "atomsAmong") (EVar "asked")) (EVar "item")) (EVar "acc")))) (EVar "found")) (EVar "items")))
(DData Public "ObservedParts" () ((variant "ObservedParts" (ConNamed (field "opSigned" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "opRest" (TyCon "String")) (field "opMentions" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "observedParts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ObservedParts")))))
(DFunDef false "observedParts" ((PVar "among") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "text") (ELam ((PVar "part")) (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EVar "part")))))) (DoLet false false (PVar "whole") (EApp (EApp (EVar "readWhole") (EVar "among")) (EVar "mid"))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readDecls") (EVar "among")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "mentions") (EApp (EApp (EDictApp "flatMap") (EVar "declRefs")) (EVar "read"))) (DoLet false false (PVar "mentioned") (EApp (EApp (EVar "omFromNames") (EVar "mentions")) (EVar "omEmpty"))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "read"))) (EVar "omEmpty"))) (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild PWild PWild PWild) () (EListLit)) (arm PWild () (EApp (EVar "valueNames") (EVar "decl")))))) (EVar "read"))) (EVar "omEmpty"))) (DoLet false false (PVar "alone") (ELam ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "defined")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "mentioned")))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (DoExpr (ERecordCreate "ObservedParts" ((fa "opSigned" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "decl")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "text") (EListLit (EVar "decl")))))) (EApp (EVar "alone") (EVar "decl"))))) (EVar "read"))) (fa "opRest" (EApp (EVar "text") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EApp (EVar "isNone") (EApp (EVar "alone") (EVar "decl"))))) (EVar "read")))) (fa "opMentions" (EApp (EVar "omKeys") (EVar "mentioned"))))))))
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
(DFunDef false "observedDecl" ((PVar "signed") (PVar "plain") (PTuple (PVar "whole") (PVar "headed"))) (EMatch (EApp (EVar "bareDecl") (EVar "whole")) (arm (PCon "DFunDef" PWild (PVar "name") (PVar "params") PWild PWild PWild) ((GBool (EApp (EApp (EApp (EApp (EVar "readsNoBody") (EVar "signed")) (EVar "plain")) (EVar "name")) (EVar "params")))) (EVar "None")) (arm (PCon "DLetGroup" PWild PWild) () (EApp (EVar "Some") (EVar "whole"))) (arm PWild () (EApp (EVar "Some") (EVar "headed")))))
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
