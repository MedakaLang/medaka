# META
source_lines=223
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/parse_imports.mdk - the grammar of `import` and
-- `export import`.

import frontend.parse_engine.{
  Parser, contextP, getPos, peekP, advance, emit, expectTok, failP, sepBy1,
  locOfSpan
}
import frontend.ast.{
  UseMember(..), UsePath(..), useMemberOrigin, useMemberAlias, Decl(..)
}
import frontend.lexer.{Token(..)}
import frontend.parse_names.{optTrailingComma, skipNewlines}

export
parseImport : Bool -> Parser Decl
parseImport pub = defer
  ctx <- contextP
  s <- getPos
  expectTok TImport
  quals <- importQuals
  path <- importPathFor quals
  e <- getPos
  noExportedAlias pub path
  skipNewlines
  deferPure (DUse pub path (locOfSpan ctx s e))

-- An `export import` may NOT be aliased, in either form.  Both would re-export a name
-- that does not exist in the module that actually defines it:
--
--   `export import m as A`        binds `A.name` — names meaningful only against OUR
--                                 private alias, which an importer could not write.
--   `export import m.{a as b}`    would re-export `b`, but a module's export table maps
--                                 (name → defining module) and the real symbol is
--                                 rebuilt from that pair — so `b` would rebuild as
--                                 `m__b`, while the symbol is `m__a`.
--
-- Rejecting is the honest option: an alias is FILE-LOCAL.  Re-export the module
-- (`export import m`) or the member under its own name (`export import m.{a}`), and let
-- the importer alias it.
noExportedAlias : Bool -> UsePath -> Parser Unit
noExportedAlias True (UseAlias _ a) =
  failP
    "`export import ... as \{a}` is not allowed; a module alias is file-local, so write `export import m` and let the importer choose its alias"
noExportedAlias True (UseGroup _ members) = failIfAliasedMember members
noExportedAlias _ _ = deferPure ()

failIfAliasedMember : List UseMember -> Parser Unit
failIfAliasedMember [] = deferPure ()
failIfAliasedMember (m :: rest) = match useMemberAlias m
  Some a =>
    failP
      "`export import` cannot rename `\{useMemberOrigin m}` as `\{a}`; re-export it under its own name, `export import m.{\{useMemberOrigin m}}`"
  None => failIfAliasedMember rest

importQuals : Parser (List String)
importQuals = defer
  first <- importIdent
  rest <- importQualRest
  deferPure (first :: rest)

importQualRest : Parser (List String)
importQualRest = defer
  t <- peekP
  importQualRestFor t

importQualRestFor : Token -> Parser (List String)
importQualRestFor TDot = defer
  advance
  x <- importIdent
  rest <- importQualRest
  deferPure (x :: rest)
importQualRestFor _ = deferPure []

importIdent : Parser String
importIdent = defer
  t <- peekP
  importIdentFor t

-- a path component: a lowercase module name, an Uppercase name (e.g.
-- `collections.HashMap`), or a keyword that is legal as a path component
-- (`test`, `data`, `type`).  `record` needs no arm of its own since #62 — it
-- lexes as a plain `TIdent` and the first arm takes it.
importIdentFor : Token -> Parser String
importIdentFor (TIdent x) = emit x
importIdentFor (TUpper x) = emit x
importIdentFor TTest = emit "test"
importIdentFor TData = emit "data"
importIdentFor TType = emit "type"
importIdentFor _ = failP "expected a module name in the import path"

importPathFor : List String -> Parser UsePath
importPathFor quals = defer
  t <- peekP
  importPathForT quals t

importPathForT : List String -> Token -> Parser UsePath
importPathForT quals TDotLBrace = defer
  advance
  ms <- sepBy1 importMember (expectTok TComma)
  optTrailingComma
  expectTok TRBrace
  noTrailingAlias "a selective import"
  deferPure (UseGroup quals ms)
importPathForT quals TDotStar = defer
  advance
  noTrailingAlias "a wildcard import"
  deferPure (UseWild quals)
importPathForT quals TAs = defer
  advance
  a <- aliasName
  deferPure (UseAlias quals a)
importPathForT quals _ = deferPure (UseName quals)

-- `import m.{a, b} as A` / `import m.* as A` are REJECTED, not silently ignored.
-- Both forms are self-contradictory: the group/wildcard says "bind these names
-- unqualified HERE", the alias says "bind them only under `A.`".  A module alias
-- (`import m as A`) already covers everything the module exports, and a member alias
-- (`import m.{a as b}`) covers renaming a single name — so neither form loses power.
noTrailingAlias : String -> Parser Unit
noTrailingAlias what = defer
  t <- peekP
  noTrailingAliasFor what t

noTrailingAliasFor : String -> Token -> Parser Unit
noTrailingAliasFor what TAs =
  failP
    "`as` cannot alias \{what}; write `import m as A` to alias the whole module"
noTrailingAliasFor _ _ = deferPure ()

importMember : Parser UseMember
importMember = defer
  s <- getPos
  t <- peekP
  importMemberFor s t

importMemberFor : Int -> Token -> Parser UseMember
importMemberFor s (TIdent x) = defer
  advance
  memberAliasOrNot s x False
importMemberFor s (TUpper x) = defer
  advance
  withAllOrNot s x
importMemberFor _ _ = failP "expected an imported name"

withAllOrNot : Int -> String -> Parser UseMember
withAllOrNot s x = defer
  t <- peekP
  withAllFor s x t

-- An Uppercase member is a TYPE, CONSTRUCTOR or INTERFACE, and none of those may be
-- aliased.  Impl coherence and constructor identity are resolved on the REAL name
-- globally, so binding one under a local alias would be a silent soundness hole, not a
-- rename.  Reject it here rather than accept-and-ignore.
withAllFor : Int -> String -> Token -> Parser UseMember
withAllFor s x TLParen = defer
  ctx <- contextP
  advance
  expectTok TDotDot
  expectTok TRParen
  q <- getPos
  noMemberAlias x
  deferPure (UseMember x True (locOfSpan ctx s q) None)
withAllFor s x _ = defer
  ctx <- contextP
  q <- getPos
  noMemberAlias x
  deferPure (UseMember x False (locOfSpan ctx s q) None)

noMemberAlias : String -> Parser Unit
noMemberAlias x = defer
  t <- peekP
  noMemberAliasFor x t

noMemberAliasFor : String -> Token -> Parser Unit
noMemberAliasFor x TAs =
  failP
    "`\{x}` is a type or constructor and cannot be aliased; import it under its own name"
noMemberAliasFor _ _ = deferPure ()

-- a value member's optional `as <alias>`: `import m.{a as b}` binds m's `a` under `b`.
memberAliasOrNot : Int -> String -> Bool -> Parser UseMember
memberAliasOrNot s x allCtors = defer
  t <- peekP
  memberAliasFor s x allCtors t

memberAliasFor : Int -> String -> Bool -> Token -> Parser UseMember
memberAliasFor s x allCtors TAs = defer
  ctx <- contextP
  advance
  a <- memberAliasName
  q <- getPos
  deferPure (UseMember x allCtors (locOfSpan ctx s q) (Some a))
memberAliasFor s x allCtors _ = defer
  ctx <- contextP
  q <- getPos
  deferPure (UseMember x allCtors (locOfSpan ctx s q) None)

-- A value member's alias is itself a value name ⇒ lowercase.
memberAliasName : Parser String
memberAliasName = defer
  t <- peekP
  memberAliasNameFor t

memberAliasNameFor : Token -> Parser String
memberAliasNameFor (TIdent x) = emit x
memberAliasNameFor (TUpper x) =
  failP
    "a value member's alias must be lowercase; `as \{x}` names a type or constructor"
memberAliasNameFor _ = failP "expected an alias after `as`"

-- A MODULE alias must be Uppercase.  It is referenced as `A.name`, which parses as a
-- field access on `A`; requiring uppercase keeps it unambiguous against `rec.field` on
-- a lowercase local (record fields are accessed with the same `.`).
aliasName : Parser String
aliasName = defer
  t <- peekP
  aliasNameFor t

aliasNameFor : Token -> Parser String
aliasNameFor (TUpper x) = emit x
aliasNameFor (TIdent x) =
  failP "a module alias must be capitalized; `as \{x}` is lowercase"
aliasNameFor _ = failP "expected an alias after `as`"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "Parser" false) (mem "contextP" false) (mem "getPos" false) (mem "peekP" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "sepBy1" false) (mem "locOfSpan" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false) (mem "useMemberAlias" false) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "optTrailingComma" false) (mem "skipNewlines" false))))
(DTypeSig true "parseImport" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseImport" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TImport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importQuals")) (ELam ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "importPathFor") (EVar "quals"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "noExportedAlias") (EVar "pub")) (EVar "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EVar "path")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e")))))))))))))))))))))
(DTypeSig false "noExportedAlias" (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`export import ... as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` is not allowed; a module alias is file-local, so write `export import m` and let the importer choose its alias")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseGroup" PWild (PVar "members"))) (EApp (EVar "failIfAliasedMember") (EVar "members")))
(DFunDef false "noExportedAlias" (PWild PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "failIfAliasedMember" (TyFun (TyApp (TyCon "List") (TyCon "UseMember")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "failIfAliasedMember" ((PList)) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "failIfAliasedMember" ((PCons (PVar "m") (PVar "rest"))) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`export import` cannot rename `")) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`; re-export it under its own name, `export import m.{"))) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "}`"))))) (arm (PCon "None") () (EApp (EVar "failIfAliasedMember") (EVar "rest")))))
(DTypeSig false "importQuals" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQuals" () (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
(DTypeSig false "importQualRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQualRest" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importQualRestFor") (EVar "t")))))
(DTypeSig false "importQualRestFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importQualRestFor" ((PCon "TDot")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "x") (EVar "rest"))))))))))
(DFunDef false "importQualRestFor" (PWild) (EApp (EVar "deferPure") (EListLit)))
(DTypeSig false "importIdent" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "importIdent" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importIdentFor") (EVar "t")))))
(DTypeSig false "importIdentFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "importIdentFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TTest")) (EApp (EVar "emit") (ELit (LString "test"))))
(DFunDef false "importIdentFor" ((PCon "TData")) (EApp (EVar "emit") (ELit (LString "data"))))
(DFunDef false "importIdentFor" ((PCon "TType")) (EApp (EVar "emit") (ELit (LString "type"))))
(DFunDef false "importIdentFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a module name in the import path"))))
(DTypeSig false "importPathFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Parser") (TyCon "UsePath"))))
(DFunDef false "importPathFor" ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importPathForT") (EVar "quals")) (EVar "t")))))
(DTypeSig false "importPathForT" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UsePath")))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotLBrace")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "importMember")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a selective import")))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "UseGroup") (EVar "quals")) (EVar "ms"))))))))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotStar")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a wildcard import")))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "UseWild") (EVar "quals"))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "aliasName")) (ELam ((PVar "a")) (EApp (EVar "deferPure") (EApp (EApp (EVar "UseAlias") (EVar "quals")) (EVar "a"))))))))
(DFunDef false "importPathForT" ((PVar "quals") PWild) (EApp (EVar "deferPure") (EApp (EVar "UseName") (EVar "quals"))))
(DTypeSig false "noTrailingAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noTrailingAlias" ((PVar "what")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noTrailingAliasFor") (EVar "what")) (EVar "t")))))
(DTypeSig false "noTrailingAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noTrailingAliasFor" ((PVar "what") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`as` cannot alias ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "; write `import m as A` to alias the whole module")))))
(DFunDef false "noTrailingAliasFor" (PWild PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "importMember" (TyApp (TyCon "Parser") (TyCon "UseMember")))
(DFunDef false "importMember" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importMemberFor") (EVar "s")) (EVar "t")))))))
(DTypeSig false "importMemberFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TIdent" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EApp (EVar "memberAliasOrNot") (EVar "s")) (EVar "x")) (EVar "False")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TUpper" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "withAllOrNot") (EVar "s")) (EVar "x")))))
(DFunDef false "importMemberFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an imported name"))))
(DTypeSig false "withAllOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "withAllOrNot" ((PVar "s") (PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "withAllFor") (EVar "s")) (EVar "x")) (EVar "t")))))
(DTypeSig false "withAllFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDotDot"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "True")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "False")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))
(DTypeSig false "noMemberAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noMemberAlias" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noMemberAliasFor") (EVar "x")) (EVar "t")))))
(DTypeSig false "noMemberAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noMemberAliasFor" ((PVar "x") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is a type or constructor and cannot be aliased; import it under its own name")))))
(DFunDef false "noMemberAliasFor" (PWild PWild) (EApp (EVar "deferPure") (ELit LUnit)))
(DTypeSig false "memberAliasOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "memberAliasOrNot" ((PVar "s") (PVar "x") (PVar "allCtors")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "memberAliasFor") (EVar "s")) (EVar "x")) (EVar "allCtors")) (EVar "t")))))
(DTypeSig false "memberAliasFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "memberAliasName")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EApp (EVar "Some") (EVar "a")))))))))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))
(DTypeSig false "memberAliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "memberAliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "memberAliasNameFor") (EVar "t")))))
(DTypeSig false "memberAliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "memberAliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "memberAliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a value member's alias must be lowercase; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` names a type or constructor")))))
(DFunDef false "memberAliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
(DTypeSig false "aliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "aliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "aliasNameFor") (EVar "t")))))
(DTypeSig false "aliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "aliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "aliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a module alias must be capitalized; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is lowercase")))))
(DFunDef false "aliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_engine") ((mem "Parser" false) (mem "contextP" false) (mem "getPos" false) (mem "peekP" false) (mem "advance" false) (mem "emit" false) (mem "expectTok" false) (mem "failP" false) (mem "sepBy1" false) (mem "locOfSpan" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false) (mem "useMemberAlias" false) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true))))
(DUse false (UseGroup ("frontend" "parse_names") ((mem "optTrailingComma" false) (mem "skipNewlines" false))))
(DTypeSig true "parseImport" (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "Decl"))))
(DFunDef false "parseImport" ((PVar "pub")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TImport"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importQuals")) (ELam ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "importPathFor") (EVar "quals"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "noExportedAlias") (EVar "pub")) (EVar "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "skipNewlines")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EVar "path")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "e")))))))))))))))))))))
(DTypeSig false "noExportedAlias" (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`export import ... as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` is not allowed; a module alias is file-local, so write `export import m` and let the importer choose its alias")))))
(DFunDef false "noExportedAlias" ((PCon "True") (PCon "UseGroup" PWild (PVar "members"))) (EApp (EVar "failIfAliasedMember") (EVar "members")))
(DFunDef false "noExportedAlias" (PWild PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "failIfAliasedMember" (TyFun (TyApp (TyCon "List") (TyCon "UseMember")) (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "failIfAliasedMember" ((PList)) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "failIfAliasedMember" ((PCons (PVar "m") (PVar "rest"))) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`export import` cannot rename `")) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`; re-export it under its own name, `export import m.{"))) (EApp (EVar "$core.display") (EApp (EVar "useMemberOrigin") (EVar "m")))) (ELit (LString "}`"))))) (arm (PCon "None") () (EApp (EVar "failIfAliasedMember") (EVar "rest")))))
(DTypeSig false "importQuals" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQuals" () (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "first") (EVar "rest"))))))))
(DTypeSig false "importQualRest" (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importQualRest" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importQualRestFor") (EVar "t")))))
(DTypeSig false "importQualRestFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importQualRestFor" ((PCon "TDot")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "importIdent")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "importQualRest")) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "x") (EVar "rest"))))))))))
(DFunDef false "importQualRestFor" (PWild) (EApp (EMethodRef "deferPure") (EListLit)))
(DTypeSig false "importIdent" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "importIdent" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "importIdentFor") (EVar "t")))))
(DTypeSig false "importIdentFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "importIdentFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "importIdentFor" ((PCon "TTest")) (EApp (EVar "emit") (ELit (LString "test"))))
(DFunDef false "importIdentFor" ((PCon "TData")) (EApp (EVar "emit") (ELit (LString "data"))))
(DFunDef false "importIdentFor" ((PCon "TType")) (EApp (EVar "emit") (ELit (LString "type"))))
(DFunDef false "importIdentFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected a module name in the import path"))))
(DTypeSig false "importPathFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Parser") (TyCon "UsePath"))))
(DFunDef false "importPathFor" ((PVar "quals")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importPathForT") (EVar "quals")) (EVar "t")))))
(DTypeSig false "importPathForT" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UsePath")))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotLBrace")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sepBy1") (EVar "importMember")) (EApp (EVar "expectTok") (EVar "TComma")))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.deferThen") (EVar "optTrailingComma")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRBrace"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a selective import")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "UseGroup") (EVar "quals")) (EVar "ms"))))))))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TDotStar")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noTrailingAlias") (ELit (LString "a wildcard import")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "UseWild") (EVar "quals"))))))))
(DFunDef false "importPathForT" ((PVar "quals") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "aliasName")) (ELam ((PVar "a")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "UseAlias") (EVar "quals")) (EVar "a"))))))))
(DFunDef false "importPathForT" ((PVar "quals") PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "UseName") (EVar "quals"))))
(DTypeSig false "noTrailingAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noTrailingAlias" ((PVar "what")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noTrailingAliasFor") (EVar "what")) (EVar "t")))))
(DTypeSig false "noTrailingAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noTrailingAliasFor" ((PVar "what") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`as` cannot alias ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "; write `import m as A` to alias the whole module")))))
(DFunDef false "noTrailingAliasFor" (PWild PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "importMember" (TyApp (TyCon "Parser") (TyCon "UseMember")))
(DFunDef false "importMember" () (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "importMemberFor") (EVar "s")) (EVar "t")))))))
(DTypeSig false "importMemberFor" (TyFun (TyCon "Int") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TIdent" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EApp (EVar "memberAliasOrNot") (EVar "s")) (EVar "x")) (EVar "False")))))
(DFunDef false "importMemberFor" ((PVar "s") (PCon "TUpper" (PVar "x"))) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "withAllOrNot") (EVar "s")) (EVar "x")))))
(DFunDef false "importMemberFor" (PWild PWild) (EApp (EVar "failP") (ELit (LString "expected an imported name"))))
(DTypeSig false "withAllOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "UseMember")))))
(DFunDef false "withAllOrNot" ((PVar "s") (PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "withAllFor") (EVar "s")) (EVar "x")) (EVar "t")))))
(DTypeSig false "withAllFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") (PCon "TLParen")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TDotDot"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "expectTok") (EVar "TRParen"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "True")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))))))))
(DFunDef false "withAllFor" ((PVar "s") (PVar "x") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "noMemberAlias") (EVar "x"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "False")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))))
(DTypeSig false "noMemberAlias" (TyFun (TyCon "String") (TyApp (TyCon "Parser") (TyCon "Unit"))))
(DFunDef false "noMemberAlias" ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EVar "noMemberAliasFor") (EVar "x")) (EVar "t")))))
(DTypeSig false "noMemberAliasFor" (TyFun (TyCon "String") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "Unit")))))
(DFunDef false "noMemberAliasFor" ((PVar "x") (PCon "TAs")) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is a type or constructor and cannot be aliased; import it under its own name")))))
(DFunDef false "noMemberAliasFor" (PWild PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DTypeSig false "memberAliasOrNot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "Parser") (TyCon "UseMember"))))))
(DFunDef false "memberAliasOrNot" ((PVar "s") (PVar "x") (PVar "allCtors")) (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "memberAliasFor") (EVar "s")) (EVar "x")) (EVar "allCtors")) (EVar "t")))))
(DTypeSig false "memberAliasFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "UseMember")))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") (PCon "TAs")) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "advance")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "memberAliasName")) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EApp (EVar "Some") (EVar "a")))))))))))))
(DFunDef false "memberAliasFor" ((PVar "s") (PVar "x") (PVar "allCtors") PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "contextP")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.deferThen") (EVar "getPos")) (ELam ((PVar "q")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "x")) (EVar "allCtors")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "s")) (EVar "q"))) (EVar "None"))))))))
(DTypeSig false "memberAliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "memberAliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "memberAliasNameFor") (EVar "t")))))
(DTypeSig false "memberAliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "memberAliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "memberAliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a value member's alias must be lowercase; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` names a type or constructor")))))
(DFunDef false "memberAliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
(DTypeSig false "aliasName" (TyApp (TyCon "Parser") (TyCon "String")))
(DFunDef false "aliasName" () (EApp (EApp (EVar "$core.deferThen") (EVar "peekP")) (ELam ((PVar "t")) (EApp (EVar "aliasNameFor") (EVar "t")))))
(DTypeSig false "aliasNameFor" (TyFun (TyCon "Token") (TyApp (TyCon "Parser") (TyCon "String"))))
(DFunDef false "aliasNameFor" ((PCon "TUpper" (PVar "x"))) (EApp (EVar "emit") (EVar "x")))
(DFunDef false "aliasNameFor" ((PCon "TIdent" (PVar "x"))) (EApp (EVar "failP") (EBinOp "++" (EBinOp "++" (ELit (LString "a module alias must be capitalized; `as ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is lowercase")))))
(DFunDef false "aliasNameFor" (PWild) (EApp (EVar "failP") (ELit (LString "expected an alias after `as`"))))
